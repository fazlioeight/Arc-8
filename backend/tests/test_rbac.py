"""RBAC + IDOR-prevention tests for app.utils.rbac.

Covers:
  * require_role allows listed roles, denies others, and platform_admin bypass.
  * Clinical-alias role mapping (spec vocab -> real roles).
  * authorize_access: owner access OK; non-owner, cross-tenant, and missing all
    raise an *identical* 403 (never 404, no existence leak).
"""
from types import SimpleNamespace

import pytest
from fastapi import HTTPException
from sqlalchemy import select

from app.models.tables import (
    PortalSavedItem,
    RbacPermission,
    RbacRole,
    RolePermission,
    Tenant,
    User,
    UserRoleAssignment,
)
from app.db.session import control_session
from app.utils.rbac import (
    Role,
    authorize_access,
    ensure_rbac_catalog,
    normalize_role,
    require_clinical_authoring_allowed,
    require_mutation_allowed,
    require_permission,
    require_role,
    sync_user_roles,
)
from app.utils.security import AuthenticatedUser

pytestmark = pytest.mark.anyio("asyncio")


def _user(role: str, *, uid: int = 1, email: str = "u@example.com", tenant_id: int = 1) -> AuthenticatedUser:
    return AuthenticatedUser(
        id=uid, email=email, tenant_id=tenant_id, tenant_key="prominencehealth",
        role=role, scopes=[], app_permissions={},
    )


# ── require_role ──────────────────────────────────────────────────────────


async def test_require_role_allows_listed_role():
    dep = require_role(Role.ADMIN)
    user = _user("admin")
    assert await dep(current_user=user) is user


async def test_require_role_denies_unlisted_role():
    dep = require_role(Role.ADMIN)
    with pytest.raises(HTTPException) as exc:
        await dep(current_user=_user("user"))
    assert exc.value.status_code == 403
    assert exc.value.detail == "Access denied"


async def test_platform_admin_bypasses_any_role_requirement():
    dep = require_role(Role.USER)  # platform_admin not even listed
    user = _user("platform_admin")
    assert await dep(current_user=user) is user


async def test_clinical_aliases_map_to_real_roles():
    # "clinician" maps to analyst; an analyst should satisfy require_role("clinician")
    assert normalize_role("CLINICIAN") == Role.ANALYST.value
    dep = require_role("clinician")
    assert await dep(current_user=_user("analyst")) is not None
    with pytest.raises(HTTPException):
        await dep(current_user=_user("user"))


# ── authorize_access (IDOR prevention) ──────────────────────────────────────


async def _seed_saved_item():
    async with control_session() as session:
        tenant = await session.scalar(select(Tenant).where(Tenant.key == "prominencehealth"))
        user = await session.scalar(
            select(User).where(User.email == "user@example.com", User.tenant_id == tenant.id)
        )
        item = PortalSavedItem(tenant_id=tenant.id, user_id=user.id, title="My saved view")
        session.add(item)
        await session.commit()
        await session.refresh(item)
        return tenant.id, user.id, item.id


async def test_owner_can_access_own_resource():
    tenant_id, user_id, item_id = await _seed_saved_item()
    async with control_session() as session:
        user = _user("user", uid=user_id, email="user@example.com", tenant_id=tenant_id)
        tenant_ctx = SimpleNamespace(id=tenant_id)
        resource = await authorize_access(session, user, tenant_ctx, item_id, "portal_saved_item")
        assert resource.id == item_id


async def test_non_owner_is_forbidden_not_found():
    tenant_id, _owner_id, item_id = await _seed_saved_item()
    async with control_session() as session:
        attacker = _user("user", uid=999_999, email="attacker@example.com", tenant_id=tenant_id)
        tenant_ctx = SimpleNamespace(id=tenant_id)
        with pytest.raises(HTTPException) as exc:
            await authorize_access(session, attacker, tenant_ctx, item_id, "portal_saved_item")
        assert exc.value.status_code == 403  # not 404
        assert exc.value.detail == "Access denied"


async def test_cross_tenant_access_is_forbidden():
    tenant_id, user_id, item_id = await _seed_saved_item()
    async with control_session() as session:
        user = _user("user", uid=user_id, email="user@example.com", tenant_id=tenant_id)
        other_tenant = SimpleNamespace(id=tenant_id + 9_999)
        with pytest.raises(HTTPException) as exc:
            await authorize_access(session, user, other_tenant, item_id, "portal_saved_item")
        assert exc.value.status_code == 403


async def test_missing_resource_is_forbidden_not_found():
    tenant_id, user_id, item_id = await _seed_saved_item()
    async with control_session() as session:
        user = _user("user", uid=user_id, email="user@example.com", tenant_id=tenant_id)
        tenant_ctx = SimpleNamespace(id=tenant_id)
        with pytest.raises(HTTPException) as exc:
            await authorize_access(session, user, tenant_ctx, item_id + 1_000_000, "portal_saved_item")
        # Same 403/"Access denied" as a real-but-forbidden row: no existence leak.
        assert exc.value.status_code == 403
        assert exc.value.detail == "Access denied"


async def test_admin_bypasses_ownership_within_tenant():
    tenant_id, _owner_id, item_id = await _seed_saved_item()
    async with control_session() as session:
        admin = _user("admin", uid=42, email="admin@example.com", tenant_id=tenant_id)
        tenant_ctx = SimpleNamespace(id=tenant_id)
        resource = await authorize_access(session, admin, tenant_ctx, item_id, "portal_saved_item")
        assert resource.id == item_id


async def test_unknown_resource_type_fails_closed():
    async with control_session() as session:
        user = _user("user")
        with pytest.raises(HTTPException) as exc:
            await authorize_access(session, user, SimpleNamespace(id=1), 1, "no_such_type")
        assert exc.value.status_code == 403


# ── Standard RBAC Tables & Multi-Role Support ──────────────────────────────


async def test_rbac_tables_seeded_and_multi_role_assignment():
    async with control_session() as session:
        roles_by_name = await ensure_rbac_catalog(session)
        await session.commit()

        assert "coordinator" in roles_by_name
        assert "compliance_auditor" in roles_by_name
        assert "business_admin" in roles_by_name

        perms = (await session.execute(select(RbacPermission))).scalars().all()
        assert len(perms) >= 15

        rps = (await session.execute(select(RolePermission))).scalars().all()
        assert len(rps) > 0

        tenant = await session.scalar(select(Tenant).where(Tenant.key == "prominencehealth"))
        user = await session.scalar(
            select(User).where(User.email == "user@example.com", User.tenant_id == tenant.id)
        )

        # Assign multiple roles to a single user
        synced = await sync_user_roles(
            session,
            user,
            ["coordinator", "compliance_auditor"],
            primary_role="coordinator",
            assigned_by="admin@prominencehealth.com",
        )
        await session.commit()
        assert synced == ["coordinator", "compliance_auditor"]
        assert user.role == "coordinator"

        assignments = (
            await session.execute(
                select(UserRoleAssignment).where(
                    UserRoleAssignment.user_id == user.id,
                    UserRoleAssignment.tenant_id == tenant.id,
                )
            )
        ).scalars().all()
        assigned_names = {a.role.name for a in assignments}
        assert assigned_names == {"coordinator", "compliance_auditor"}

        # Verify multi-role user gets union of permissions from both roles
        multi_role_user = AuthenticatedUser(
            id=user.id,
            email=user.email,
            tenant_id=tenant.id,
            tenant_key=tenant.key,
            role="coordinator",
            roles=["coordinator", "compliance_auditor"],
            scopes=[],
            app_permissions={},
        )
        # m360:write comes from coordinator; audit:read comes from compliance_auditor
        assert await require_permission("m360:write")(current_user=multi_role_user) is multi_role_user
        assert await require_permission("audit:read")(current_user=multi_role_user) is multi_role_user
        assert await require_role("compliance_auditor")(current_user=multi_role_user) is multi_role_user
        assert await require_role("coordinator")(current_user=multi_role_user) is multi_role_user
        assert await require_mutation_allowed()(current_user=multi_role_user) is multi_role_user
        assert await require_clinical_authoring_allowed()(current_user=multi_role_user) is multi_role_user

        # Restore original role for other tests
        await sync_user_roles(session, user, ["analyst"], primary_role="analyst")
        await session.commit()
