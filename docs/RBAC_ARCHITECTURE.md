# Arc-8 Standard RBAC Architecture & Implementation Guide

Arc-8 enforces **database-backed, deny-by-default, multi-role Role-Based Access Control (RBAC)** layered on top of strict multi-tenant isolation and per-application entitlements.

---

## 1. Design Principles

1. **Tenant Isolation First:** Every request resolves a `TenantContext` (`X-Tenant-Key` header or mapped hostname). All role assignments (`user_roles`) and resource lookups are strictly tenant-scoped.
2. **Normalized Relational RBAC:** Canonical roles, granular permission codes, role-to-permission mappings, and user-to-role assignments live in four normalized control-plane tables (`roles`, `permissions`, `role_permissions`, `user_roles`).
3. **Multi-Role Support with Union Semantics:** A single user can hold multiple roles simultaneously (for example, `coordinator` + `compliance_auditor`). Effective permissions are computed as the **union** of all permissions granted by the user's assigned roles.
4. **Backward Compatibility:** `users.role` remains populated and automatically synchronized with the user's **primary role** (`is_primary = true` in `user_roles`), ensuring legacy callers and tokens continue working seamlessly. Fine-grained per-app entitlements in `users.app_permissions` compose alongside RBAC.
5. **Deny-by-Default & Anti-Enumeration:** Unlisted permissions, unmapped roles, missing resources, wrong-tenant rows, and non-owned rows all fail closed with an identical `HTTP 403 ("Access denied")` rather than `404`, preventing resource existence leaks (IDOR protection).

---

## 2. Control-Plane Database Schema

Defined in `backend/app/models/tables.py` (`ControlBase`) and migrated via Alembic revision `20260623_000022` (`backend/alembic/versions/20260623_000022_standard_rbac_tables.py`):

| Table | ORM Model | Purpose | Key Columns & Constraints |
| :--- | :--- | :--- | :--- |
| `roles` | `RbacRole` | Canonical role catalog | `id`, `name` (unique, indexed), `display_name`, `description`, `is_system`, `created_at`, `updated_at` |
| `permissions` | `RbacPermission` | Granular capability catalog (`<module>:<action>`) | `id`, `code` (unique, indexed), `module` (indexed), `description`, `created_at` |
| `role_permissions` | `RolePermission` | Many-to-many role ↔ permission mapping | `id`, `role_id` (FK → `roles.id` CASCADE), `permission_id` (FK → `permissions.id` CASCADE), `UNIQUE(role_id, permission_id)` |
| `user_roles` | `UserRoleAssignment` | Tenant-scoped many-to-many user ↔ role mapping | `id`, `tenant_id` (FK → `tenants.id` CASCADE), `user_id` (FK → `users.id` CASCADE), `role_id` (FK → `roles.id` CASCADE), `is_primary`, `assigned_by`, `created_at`, `UNIQUE(tenant_id, user_id, role_id)` |

### Automatic Startup Seeding & Backfill

On FastAPI startup (`seed_rbac_tables_on_startup()` in `backend/app/main.py`):
1. Ensures the control-plane tables exist (`ControlBase.metadata.create_all`).
2. Executes `ensure_rbac_catalog(session)` (`backend/app/utils/rbac.py`), which idempotently:
   - Seeds all 14 system roles into `roles`.
   - Seeds all 31 canonical permission codes into `permissions`.
   - Populates `role_permissions` (178 default mappings, granting `platform_admin` all 31 permissions).
   - Backfills `user_roles` (`is_primary = true`, `assigned_by = "system"`) for every existing `users` row that does not yet have a role assignment.

Whenever roles are assigned or updated via the Admin API, `sync_user_roles(session, user, role_names, primary_role=..., assigned_by=...)` atomically reconciles `user_roles` and keeps `users.role` synced to the primary role.

---

## 3. Canonical Role Catalog (14 Roles)

Defined by `Role` and `ROLE_METADATA` in `backend/app/utils/rbac.py`:

| Role (`roles.name`) | Display Name | Category | Summary / Scope |
| :--- | :--- | :--- | :--- |
| `platform_admin` | Platform Administrator | Superuser | Cross-tenant superuser; satisfies any `require_role` / `require_permission` check |
| `admin` | Tenant Administrator | Admin | Full administrative and operational access within a tenant |
| `business_admin` | Business Administrator | Admin | Manages templates, policies, rules, channels, queues, settings, and users (cannot author clinical records) |
| `payer_executive` | Payer Executive | Executive | Dashboards, analytics, and plan performance read access |
| `supervisor` | Clinical Supervisor | Clinical / Ops | Care coordination, escalations queue, audit read, and settings management |
| `coordinator` | Care Coordinator | Clinical / Ops | Member 360 care journeys, tasks, outreach, notes, documents, and ride bookings |
| `compliance_auditor` | Compliance Auditor | Compliance | Strict read-only access to audit trails, audit exports, compliance, documents, and member records |
| `clinician` | Clinician | Clinical | Clinical access to Member 360 records, notes, labs, and medications (alias → `analyst` capability set) |
| `nurse` | Nurse | Clinical | Nursing access to Member 360 care plans, clinical data, and outreach (alias → `analyst` capability set) |
| `coder` | Medical Coder | Clinical / Coding | Risk adjustment and HCC coding workbench access (alias → `analyst` capability set) |
| `billing` | Billing Specialist | Revenue / Claims | Claims, accumulators, and billing analytics access (alias → `analyst` capability set) |
| `patient` | Patient / Member | Member | Member-facing portal and self-service access (alias → `user` capability set) |
| `analyst` | Clinical / Data Analyst | Legacy / Clinical | Analytical and clinical read/write access across member data |
| `user` | Standard User | Legacy / Base | Basic read access to Member 360, timeline, and documents |

### Role Aliases

`normalize_role()` resolves case-insensitive aliases (e.g., `care_coordinator` / `Care Coordinator` → `coordinator`, `auditor` → `compliance_auditor`, `clinician` / `nurse` / `billing` / `coder` → `analyst`, `patient` → `user`) so route dependencies using clinical spec vocabulary map cleanly to runtime capabilities.

---

## 4. Permission Catalog & Capability Matrix (31 Permissions)

Permissions follow `<module>:<action>` naming and are enforced deny-by-default via `ROLE_CAPABILITIES`:

| Module | Permission Codes |
| :--- | :--- |
| **Member 360 (`m360`, `timeline`, `notes`, `journey`, `gaps`, `medications`, `labs`, `documents`)** | `m360:read`, `m360:write`, `timeline:read`, `timeline:write`, `notes:read`, `notes:write`, `journey:read`, `journey:write`, `gaps:read`, `medications:read`, `labs:read`, `documents:read`, `documents:write` |
| **Tasks & Rides (`tasks`, `rides`)** | `tasks:read`, `tasks:write`, `tasks:escalations`, `rides:manage` |
| **Administration (`admin`, `settings`, `user`)** | `admin:templates`, `admin:policies`, `admin:rules`, `admin:channels`, `admin:queues`, `admin:users`, `settings:manage`, `user:manage` |
| **Audit & Compliance (`audit`, `compliance`)** | `audit:read`, `audit:export`, `compliance:read` |
| **Executive Analytics (`dashboard`, `analytics`, `plan_performance`)** | `dashboard:read`, `analytics:read`, `plan_performance:read` |

### Default Role-to-Capability Grants

- **`platform_admin`**: All 31 permissions (superuser bypass).
- **`admin`**: All Member 360, Tasks/Escalations, Rides, Admin (`admin:*`), `audit:read`, `settings:manage`, `user:manage`.
- **`supervisor`**: All Member 360, Tasks/Escalations, Rides, `audit:read`, `settings:manage`.
- **`coordinator`**: All Member 360, `tasks:read`, `tasks:write`, `rides:manage`.
- **`business_admin`**: `m360:read`, `admin:templates`, `admin:policies`, `admin:rules`, `admin:channels`, `admin:queues`, `admin:users`, `audit:read`, `settings:manage`, `user:manage`.
- **`compliance_auditor`**: `m360:read`, `timeline:read`, `audit:read`, `audit:export`, `compliance:read`, `documents:read`, `notes:read`.
- **`payer_executive`**: `dashboard:read`, `analytics:read`, `plan_performance:read`.
- **`analyst` (and `clinician`, `nurse`, `coder`, `billing`)**: `m360:read`, `m360:write`, `timeline:read`, `notes:read`, `notes:write`, `journey:read`, `journey:write`, `gaps:read`, `medications:read`, `labs:read`, `documents:read`, `tasks:read`.
- **`user` (and `patient`)**: `m360:read`, `timeline:read`, `documents:read`.

---

## 5. Backend Enforcement Helpers

### `AuthenticatedUser.effective_roles` (`backend/app/utils/security.py`)

`get_current_user()` aggregates roles from `users.role`, the eager-loaded `user_roles` relationship (`lazy="selectin"`), and the JWT `roles` claim into `AuthenticatedUser.roles`. The `effective_roles` property deduplicates and guarantees at least one role.

### FastAPI Dependencies (`backend/app/utils/rbac.py` & `security.py`)

| Helper | Behavior |
| :--- | :--- |
| `require_role(*allowed)` | Allows access if **any** role in `effective_roles` matches `allowed` (after alias normalization) or if the user holds `platform_admin`. Otherwise raises `403 Access denied`. |
| `require_permission(code)` | Computes the union of `ROLE_CAPABILITIES` across all roles in `effective_roles` (superuser bypass for `platform_admin`). Denies with `403` if `code` is not granted. |
| `require_mutation_allowed()` | Blocks writes (`403`) for users whose **only** role is `compliance_auditor`. Multi-role users who also hold a write-capable role are permitted. |
| `require_clinical_authoring_allowed()` | Blocks clinical authoring (`403`) if the user only holds `compliance_auditor` and/or `business_admin`. |
| `require_admin` / `require_platform_admin` | Checks `effective_roles` for `{admin, platform_admin, business_admin}` or `platform_admin` respectively. |
| `authorize_access(...)` / `require_ownership(...)` | Enforces tenant scoping + resource ownership via `ResourcePolicy` (`portal_saved_item`, `portal_todo`, `user_preference`, or inline policies). Privileged roles (`admin`, `platform_admin`, `business_admin`, `supervisor`) bypass owner checks within their own tenant. All failures return `403 Access denied`. |

---

## 6. JWT Claims & API Surface

### Authentication & Session Context
- **`POST /api/login`** and **`GET /api/tenant/self`** return both:
  - `role`: primary role string (backward compatible)
  - `roles`: `list[str]` containing all assigned roles for the authenticated user
- Issued JWT access tokens include both `"role"` and `"roles"` claims.

### Admin RBAC & User Management (`backend/app/routes/admin.py`)
All routes below require `require_admin` (tenant admin, business admin, or platform admin). Only `platform_admin` can assign or modify `platform_admin` accounts.

| Endpoint | Purpose |
| :--- | :--- |
| `GET /api/admin/roles` | Ensures the RBAC catalog is seeded and returns `RbacCatalogResponse` (`roles[]` with their granted `permissions[]`, plus the full `permissions[]` catalog). |
| `GET /api/admin/users` | Lists tenant users with both `role` (primary) and `roles[]` (all assigned roles). |
| `POST /api/admin/users` | Creates a user with `role` and optional `roles[]`, calls `sync_user_roles(...)`, and records an audit event. |
| `PATCH /api/admin/users/{user_id}` | Updates user status, password, application entitlements, primary `role`, and/or multi-role `roles[]` via `sync_user_roles(...)` with audit logging. |

---

## 7. Frontend Integration

- **`frontend/src/context/AuthContext.js`**: Normalizes and persists both `role` and `roles[]` from login/session state and exposes `roles: effectiveRoles` (respecting impersonation state when active).
- **`frontend/src/hooks/usePermissions.js`**:
  - Exposes `currentRole` (primary) and `currentRoles` (normalized multi-role array).
  - Computes effective frontend permissions as the **union** across all roles in `currentRoles` (unless per-user overrides are explicitly configured).
  - `hasRole(...roles)` checks whether **any** role in `currentRoles` matches.
  - `isAdmin` and `isPlatformAdmin` check membership in `currentRoles`.
- **`frontend/src/pages/platform/admin/MasterAdminPage.js`**: Supports selecting a primary role plus toggling additional multi-role assignments when creating or editing users (`handleToggleUserRole`), always preserving at least one role.
- **`frontend/src/components/RolePrivilegesManager.js`**: Provides role/privilege matrix inspection and multi-role user provisioning and editing backed by `/api/admin/users`.

---

## 8. Testing

Automated unit and integration tests live in `backend/tests/test_rbac.py`, covering:
- `require_role` allow/deny, `platform_admin` bypass, and clinical alias normalization
- `authorize_access` IDOR / anti-enumeration guarantees (owner OK; non-owner, cross-tenant, missing, and unknown resource types all return identical `403 Access denied`; tenant admin override)
- `ensure_rbac_catalog` table seeding (`roles`, `permissions`, `role_permissions`)
- `sync_user_roles` multi-role assignment and primary-role sync (`users.role`)
- Multi-role permission union across `require_permission`, `require_role`, `require_mutation_allowed`, and `require_clinical_authoring_allowed`

Run inside Docker:
```powershell
docker exec -it arc8-backend pytest tests/test_rbac.py -v
```
