# Arc8 (HERO / RAT 2.0) — Complete Senior Developer Onboarding & Architecture Manual

Welcome to the **Arc8** engineering team! This manual is your self-service reference for setting up the **standardized 4-container Docker stack**, navigating the codebase, locating exact files for any feature, and following our full-stack engineering conventions.

---

## Table of Contents
1. [System Overview & Core Capabilities](#1-system-overview--core-capabilities)
2. [Docker Container Topology & Local Setup](#2-docker-container-topology--local-setup)
3. [Deep-Dive Backend Architecture (`backend/app/`)](#3-deep-dive-backend-architecture-backendapp)
4. [Deep-Dive Database Model Guide (`ControlBase` vs. `TenantDataBase`)](#4-deep-dive-database-model-guide-controlbase-vs-tenantdatabase)
5. [Deep-Dive Frontend Architecture (`frontend/src/`)](#5-deep-dive-frontend-architecture-frontendsrc)
6. ["Where Do I Find...?" — Complete Feature-to-File Lookup Table](#6-where-do-i-find--complete-feature-to-file-lookup-table)
7. [Step-by-Step Guide: How to Build or Modify a Feature](#7-step-by-step-guide-how-to-build-or-modify-a-feature)
8. [Daily Docker Commands, Testing & Debugging Cheat-Sheet](#8-daily-docker-commands-testing--debugging-cheat-sheet)

---

## 1. System Overview & Core Capabilities

**Arc8 (HERO / RAT 2.0)** is a HIPAA-conscious, multi-tenant healthcare analytics, risk adjustment (RAF), and medical coding platform built for payer organizations (such as **Prominence Health**). It consolidates internal and external clinical workflows into one platform:

- **Internal Coding Programs (PHA, PCF, PCPE) & Coding Workbench:** Worklist management, chart chases, DOS-driven ICD-10/CPT selection, MAO-004 ingestion, provider education, and suspecting funnels.
- **Member 360 & Member Portal Lab:** Longitudinal patient profiles, risk intelligence, care journeys, care options, plan performance console, and member document storage.
- **Executive Analytics & RAF Cockpit:** Real-time RAF delta timelines, Deadline Radar with CSV export, BUR intelligence, utilization outlier detection, and provider performance heatmaps.
- **Data Ingestion & Live Client Pipelines:** Drag-and-drop CSV/TXT/XLSX Job Center, FHIR clinical imports, and UHS SFTP automated importers.
- **Operations & AI Assistants:** Ride Booking & transportation partner management, AI-assisted coding/analytics chat, Tenant Master Admin Console, and Platform Staff Console.

---

## 2. Docker Container Topology & Local Setup

To ensure 100% parity across all developers, **all local development runs inside our 4-container Docker Compose stack** defined in `docker-compose.yml`.

### Container Architecture Diagram

```text
+---------------------------------------------------------------------------------+
|                         DOCKER COMPOSE NETWORK (Arc8)                           |
|                                                                                 |
|  +---------------------------------------------------------------------------+  |
|  | 1. arc8-frontend (Multi-stage Node 20 build -> nginx:alpine)              |  |
|  |    Host URL: http://localhost:7777  --->  Container Port: 3000            |  |
|  |    - Bind Mount: ./frontend/build -> /usr/share/nginx/html:ro             |  |
|  |    - Nginx Config: frontend/nginx.conf                                    |  |
|  |      * Proxies /api/*            -> http://backend:8000/api/              |  |
|  |      * Proxies /health/*         -> http://backend:8000/health/           |  |
|  |      * Proxies /overutilization/ & /member/{id}/(costs|risk) -> backend   |  |
|  +-------------------------------------+-------------------------------------+  |
|                                        |                                        |
|                                        v                                        |
|  +---------------------------------------------------------------------------+  |
|  | 2. arc8-backend (python:3.12-slim + Gunicorn / UvicornWorker x2)          |  |
|  |    Host URL: http://localhost:8989  --->  Container Port: 8000            |  |
|  |    - Live Bind Mount: ./backend -> /app                                   |  |
|  |    - Entrypoint: docker/backend-entrypoint.sh                             |  |
|  |      * Auto-runs scripts/seed_prominence.py & seed_prominence_demo.py     |  |
|  |      * Starts gunicorn -w 2 -k uvicorn.workers.UvicornWorker app.main:app |  |
|  +-------------------+-----------------------------------+-------------------+  |
|                      |                                   |                      |
|                      v                                   v                      |
|  +-------------------------------------+   +---------------------------------+  |
|  | 3. arc8-postgres (postgres:16-alpine)|   | 4. arc8-redis (redis:7-alpine)  |  |
|  |    Host Port: localhost:5432        |   |    Host Port: localhost:6379    |  |
|  |    Init Script: docker/init-db.sh   |   |    - Password auth enabled      |  |
|  |    - DB 1: arc8_control             |   |    - AOF persistence (--append) |  |
|  |      (Control Plane: Tenants, Users,|   |    - Powers RateLimitMiddleware,|  |
|  |       Staff, Flags, Audit Events)   |   |      auth lockout & JTI revoke  |  |
|  |    - DB 2: prominence_tenant        |   +---------------------------------+  |
|  |      (Tenant Data Plane: Members,   |                                        |
|  |       Coding, Chases, RAF, Rides)   |                                        |
|  +-------------------------------------+                                        |
+---------------------------------------------------------------------------------+
```

### Required Prerequisites Before Running the 1-Click Installer

Before running the installer script, ensure the following are installed/configured on your workstation:
1. **Docker Desktop (Required):** Installed and **currently running** (with WSL2 / Linux containers enabled).
2. **Git (Required):** For source control and repository updates.
3. **Database & Port Note (`localhost:5432`, `6379`, `7777`, `8989`):**
   - **PostgreSQL 16 (`arc8-postgres`) and Redis 7 (`arc8-redis`) run automatically inside Docker**—you do **not** need to install a separate SQL Server or Windows Postgres server to run the app.
   - **Important:** If you already have a local Windows PostgreSQL service running on port `5432`, **stop that Windows service first** so it doesn't conflict with the `arc8-postgres` container!
   - *(Optional Recommended Tools)*: Install **pgAdmin 4** or **DBeaver** on your PC if you want a visual SQL client to connect to `localhost:5432` (`user: postgres` / `pass: postgres`), plus **Node.js 20+** and **Python 3.12+** for IDE autocomplete.

---

### Step-by-Step First-Time Setup

#### Option A: One-Click Clean Docker Installer (`.\import-arc8.ps1` — Recommended)
Run our 1-click installer script in PowerShell from the repository root (`Arc-8/`):
```powershell
.\import-arc8.ps1
```
> **Note:** `.\import-arc8.ps1` performs a **100% clean installation**. It will prompt you to type `YES`, check that Docker Desktop is running, **completely wipe and remove any previous Arc-8 Docker containers and database volumes** (`docker compose down -v --remove-orphans`), load `arc8_docker_images.tar` (or build fresh images if `.tar` is not present), boot all 4 containers, and restore the full `arc8_db_backup.sql` database dump into `arc8-postgres`.

#### Option B: Manual Docker Compose Clean Install
If you prefer running the steps manually in PowerShell:
```powershell
# 1. Remove any previous Arc-8 containers and volumes for a clean slate
docker compose down -v --remove-orphans

# 2. Build and start all 4 containers
docker compose up -d --build

# 3. Restore the full database dump into arc8-postgres
Get-Content "arc8_db_backup.sql" | docker exec -i arc8-postgres psql -U postgres
docker restart arc8-backend

# 4. Verify all 4 containers are up and healthy
docker ps
```

### Local Access URLs & Credentials

| Service | Container | Host URL / Port | Credentials / Notes |
| :--- | :--- | :--- | :--- |
| **Frontend Portal (Nginx)** | `arc8-frontend` | **http://localhost:7777** | Main web UI; proxies `/api/*` to backend |
| **Backend API & Swagger** | `arc8-backend` | **http://localhost:8989/docs** | Direct FastAPI endpoint & OpenAPI UI |
| **PostgreSQL 16** | `arc8-postgres` | `localhost:5432` | User: `postgres` / Pass: `postgres` |
| **Redis 7** | `arc8-redis` | `localhost:6379` | Password configured in `docker-compose.yml` |

- **Default Tenant Admin Login:** `admin@prominencehealth.com` / `admin` (Tenant Key: `prominencehealth`)
- **Demo Shortcut Login (`ALLOW_DUMMY_LOGIN=true`):** `admin@admin.com` / `admin`

---

## 3. Deep-Dive Backend Architecture (`backend/app/`)

### 3.1 Request Pipeline & Middleware (`backend/app/main.py`)
When an HTTP request hits `arc8-backend`, it traverses the following middleware stack registered in `backend/app/main.py`:

1. **`RequestLoggingMiddleware` (`app/middleware/request_logging.py`):**
   Emits structured JSON request/response logs with timing, correlation IDs, actor, and resolved tenant key.
2. **`MemberEdgeGuardMiddleware` (`app/middleware/member_edge_guard.py`):**
   Guards `/api/member/*` routes when a shared member-edge secret is provisioned, rejecting unauthorized direct edge calls before any DB work occurs.
3. **`TenantMiddleware` (`app/middleware/tenant.py`):**
   Resolves the active tenant for every request using:
   - The `X-Tenant-Key` HTTP header (primary mechanism used by the React SPA).
   - Hostname mapping via `settings.ALLOWED_TENANT_HOSTS` (e.g., `arc8-mvp.site -> prominencehealth`).
   - Fallback `default_tenant="prominencehealth"` in non-production environments.
   It queries the Control Plane for the tenant metadata and attaches a `TenantContext` dataclass (`app/db/tenant_manager.py`) to `request.state.tenant`.
4. **`RateLimitMiddleware` (`app/middleware/rate_limit.py`) & `SecurityHeadersMiddleware` (`app/middleware/security_headers.py`):**
   Enforces Redis-backed per-tenant rate limits (`X-RateLimit-*` headers) and attaches strict HIPAA security headers.

### 3.2 Control Plane vs. Tenant Data Plane Sessions
FastAPI endpoints use Dependency Injection (`Depends(...)`) to access the appropriate database plane:

- **Control Plane Session (`get_control_session` in `app/db/session.py`):**
  Connects to `CONTROL_DATABASE_URL` (`arc8_control`). Use this **only** when querying or mutating global tables (`Tenant`, `User`, `StaffUser`, `TenantAuditEvent`, `DocsArticle`, `PortalSavedItem`, `UserPreference`).
- **Tenant Data Plane Session (`get_tenant_session` in `app/dependencies/tenant.py`):**
  Reads `request.state.tenant` (`TenantContext`) and acquires an `AsyncSession` from `tenant_connection_manager` (`app/db/tenant_manager.py`).
  - `tenant_connection_manager` maintains an **LRU cache of async SQLAlchemy engines** (default size `32`), automatically bootstrapping missing tenant tables (`TenantDataBase.metadata.create_all`) and PostgreSQL helper functions (`app/db/tenant_functions.sql`) on first connection.

### 3.3 Authentication, RBAC, Encryption & HIPAA Auditing (`backend/app/utils/`)
- **JWT & Refresh Token Lifecycle (`app/utils/security.py`):**
  Handles access token creation (`create_access_token`, carrying both primary `role` and multi-role `roles[]` claims), refresh token rotation (`rotate_refresh_token`), JTI revocation (`revoke_jti`), `AuthenticatedUser.effective_roles`, and application permission filtering (`filter_application_permissions`).
- **Normalized Multi-Role RBAC (`app/utils/rbac.py` & `docs/RBAC_ARCHITECTURE.md`):**
  Uses control-plane tables `roles`, `permissions`, `role_permissions`, and `user_roles` (Alembic revision `20260623_000022`, auto-seeded and backfilled on startup via `seed_rbac_tables_on_startup()` / `ensure_rbac_catalog()`). Enforces deny-by-default authorization (`require_role`, `require_permission`, `require_mutation_allowed`, `require_clinical_authoring_allowed`, and tenant/ownership IDOR protection via `authorize_access` returning uniform `403 Access denied`). Multi-role assignments evaluate permissions as a union while keeping `users.role` synced to the primary role.
- **Enterprise SSO (`app/services/azure_auth.py` & `app/services/oidc_auth.py`):**
  Supports Microsoft Entra ID (`/api/auth/azure/exchange`) and generic OIDC code exchange.
- **Field-Level Encryption (`app/utils/encryption.py`):**
  Provides SQLAlchemy `EncryptedString` column types encrypted with `settings.FIELD_ENCRYPTION_KEY` (Fernet) for sensitive PHI columns at rest.
- **Dual Audit Logging (`app/utils/audit_logger.py` & `app/utils/phi_audit.py`):**
  `record_audit_event()` writes immutable audit records to both the Control Plane table (`tenant_audit_events`) and local disk (`logs/audit.log` and `logs/phi_audit.log`).

---

## 4. Deep-Dive Database Model Guide (`ControlBase` vs. `TenantDataBase`)

All SQLAlchemy ORM models live in `backend/app/models/` and inherit from one of two declarative bases defined in `backend/app/models/tables.py`:

| Model File | Declarative Base | Target Database | Key Entities / Purpose |
| :--- | :--- | :--- | :--- |
| `app/models/tables.py` | `ControlBase` & `TenantDataBase` | `arc8_control` & `prominence_tenant` | **Control:** `Tenant`, `User`, `RbacRole` (`roles`), `RbacPermission` (`permissions`), `RolePermission` (`role_permissions`), `UserRoleAssignment` (`user_roles`), `StaffUser`, `TenantAuditEvent`, `PortalSavedItem`, `PortalTodo`, `UserPreference`, `DocsArticle`.<br>**Tenant:** Core `Member`, `Provider`, `Claim`, risk scores, utilization, and base clinical tables. |
| `app/models/coding.py` | `TenantDataBase` | `prominence_tenant` | Coding worklists, chart chases, coder notes, attachments, MAO-004 records, and provider education tables. |
| `app/models/dashboard_facts.py` | `TenantDataBase` | `prominence_tenant` | Pre-aggregated/deterministic RAF delta timelines, suspects funnels, deadline radar buckets, and heatmap facts. |
| `app/models/analytics_models.py` | `TenantDataBase` | `prominence_tenant` | Financial, clinical, and capitation analytics models. |
| `app/models/member360.py` | `TenantDataBase` | `prominence_tenant` | Member 360 care journeys, tasks, risk intelligence, care options, messages, documents, and plan performance records. |
| `app/models/member_portal.py` | `TenantDataBase` | `prominence_tenant` | Member-facing portal sessions, documents, and provider associations. |
| `app/models/ride_booking.py` | `TenantDataBase` | `prominence_tenant` | Transportation ride requests, ride partners, partner availability schedules, billing profiles, and payment records. |
| `app/models/chat.py`, `chat_history.py`, `chat_projects.py` | `TenantDataBase` | `prominence_tenant` | AI chat threads, message history, artifacts, and project workspaces. |
| `app/models/usage.py` | `ControlBase` / `TenantDataBase` | `arc8_control` | Tenant API usage counters and daily quota tracking. |

---

## 5. Deep-Dive Frontend Architecture (`frontend/src/`)

The frontend is a React Single-Page Application (built with **CRACO** + **Tailwind CSS**) located in `frontend/`.

### 5.1 Routing & Lazy Loading (`frontend/src/App.js` & `frontend/src/constants/routes.js`)
- All route path constants are centralized in `frontend/src/constants/routes.js` (`ROUTES`).
- `frontend/src/App.js` lazy-loads every page component and wraps the application in 6 global context providers (`frontend/src/context/`):
  1. **`AuthContext.js`:** Manages JWT access/refresh tokens, active tenant key (`X-Tenant-Key`), purchased application entitlements, session inactivity lock timer (`SessionLockOverlay`), and `mustChangePassword` enforcement.
  2. **`CommandPaletteContext.js`:** Powers the global `Ctrl+K` / `Cmd+K` quick-navigation palette (`components/CommandPalette.js`).
  3. **`UserPreferencesContext.js`:** Persists user workspace settings to `/api/settings/preferences`.
  4. **`GuidedTourContext.js`:** Drives interactive onboarding walkthroughs (`components/GuidedTourOverlay.js`).
  5. **`NotificationsContext.js`:** Global toast and notification center state.
  6. **`ThemeContext.js`:** Light/dark theme state.

### 5.2 API Communication (`frontend/src/services/`)
- **`fetchInterceptor.js`:** Patches `window.fetch` globally so any authenticated request returning `HTTP 401` dispatches an `auth:unauthorized` event, cleanly clearing the session in `AuthContext` and redirecting to `/login`.
- Every feature has a dedicated service client in `frontend/src/services/` (e.g., `codingService.js`, `dashboardService.js`, `member360LabService.js`, `rideBookingService.js`) that attaches `Authorization: Bearer <token>` and `X-Tenant-Key`.

---

## 6. "Where Do I Find...?" — Complete Feature-to-File Lookup Table

Use this lookup table whenever you need to locate, debug, or extend any feature in the system:

| Feature / Workspace | Frontend URL (`constants/routes.js`) | Frontend Page Folder (`frontend/src/pages/`) | Frontend API Client (`frontend/src/services/`) | Backend FastAPI Router (`backend/app/routes/`) | Backend Service Logic (`backend/app/services/`) | Backend Pydantic Schema (`backend/app/schemas/`) |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **Login, Auth, SSO & MFA** | `/login`, `/change-password` | `website/Login.js`, `website/ChangePassword.js` | `context/AuthContext.js`, `fetchInterceptor.js` | `main.py`, `auth.py` | `azure_auth.py`, `oidc_auth.py`, `utils/security.py` | `types.py` |
| **Portal Home & Saved Todos** | `/portal` | `platform/portal_page/` | `settingsService.js` | `portal.py` | `tenant_registry.py` | `portal.py` |
| **Executive Dashboard & RAF Cockpit** | `/dashboard` | `platform/dashboard/` | `dashboardService.js`, `dashboardTransforms.js`, `utilizationService.js` | `dashboard.py`, `analytics.py`, `utilization.py` | `dashboard_metrics.py`, `analytics_service.py` | `dashboard.py` |
| **Internal Coding, Chases & Workbench** | `/coding`, `/coding/chases`, `/coding/workbench` | `platform/coding/` (`CodingWorklistPage`, `CodingChasePage`, `WorkbenchPage`) | `codingService.js`, `workbenchService.js` | `coding.py`, `coding_dashboards.py`, `workbench.py`, `terminology.py` | `coding_members.py`, `coding_dashboards.py`, `coding_status.py`, `mao_analysis.py`, `submission_builder.py` | `coding.py`, `coding_dashboards.py`, `workbench.py`, `terminology.py` |
| **Providers Directory & Heatmaps** | `/providers` | `platform/providers/` (`ProvidersPage`, `ProviderDetailPage`) | `codingService.js`, `dashboardService.js` | `coding.py`, `dashboard.py` | `provider_search.py`, `dashboard_metrics.py` | `coding.py`, `dashboard.py` |
| **Member 360 & Lab Workspaces** | `/member-360`, `/member360/*` | `platform/Member-360/`, `platform/member360-lab/` | `member360LabService.js`, `member360AdminService.js`, `memberCostService.js`, `memberRiskService.js`, `planPerformanceService.js` | `member360.py`, `member360_admin.py`, `member_cost.py`, `member_risk.py`, `member_portal*.py` | `member360.py`, `member360_admin.py`, `member360_storage.py`, `risk_prioritization.py`, `member_identity.py` | `member360.py`, `member360_admin.py`, `member_portal.py` |
| **Job Center, FHIR & SFTP Imports** | `/jobs/status-center`, `/jobs/import-data` | `platform/jobs/` (`JobStatusCenter`, `ImportDataPage`) | `importsService.js` | `imports.py`, `live_client_apis.py` | `data_imports.py`, `fhir_imports.py`, `fhir_client.py`, `uhs_sftp_importer.py`, `live_client_apis.py` | `admin.py` |
| **Ride Booking & Partners** | `/ride-booking` | `platform/ride-booking/RideBookingPage.js` | `rideBookingService.js` | `ride_booking.py` | `geocoding.py` | `ride_booking.py` |
| **AI Assistant & Chat** | `/chat` | `platform/chat/ChatPage.js` | `aiService.ts`, `chatService.js` | `ai.py`, `chat.py` | `services/ai/`, `services/chat/` | `ai.py`, `chat_history.py`, `chat_projects.py`, `chat_export.py` |
| **Knowledge Docs** | `/docs` | `docs/Docs.js` | `docsService.js` | `docs.py` | — | `docs.py` |
| **Tenant Master Admin & RBAC** | `/admin/master` | `platform/admin/MasterAdminPage.js`, `components/RolePrivilegesManager.js` | `adminService.js`, `hooks/usePermissions.js` | `admin.py` | `utils/rbac.py`, `utils/security.py`, `provisioning.py`, `tenant_registry.py` | `admin.py` |
| **Platform Staff Console** | `/staff`, `/staff/users` | `platform/staff/` (`StaffConsole`, `StaffUsers`) | `staffService.js` | `staff.py` | `provisioning.py` | `admin.py` |

---

## 7. Step-by-Step Guide: How to Build or Modify a Feature

Whenever you pick up a task to add a new endpoint, database column, or UI feature, follow this 4-step workflow:

### Step 1: Database Model & Pydantic Schema
1. Identify whether the table belongs in the **Control Plane** (`ControlBase` in `app/models/tables.py`) or **Tenant Data Plane** (`TenantDataBase` in `app/models/coding.py`, `member360.py`, `ride_booking.py`, etc.).
2. Add or modify the SQLAlchemy model class. If storing sensitive PHI strings, use `EncryptedString` from `app/utils/encryption.py`.
3. Define or update the request/response Pydantic models in `backend/app/schemas/<domain>.py`.

### Step 2: Business Logic in `backend/app/services/`
1. Write all database queries, aggregations, and domain transformations inside `backend/app/services/<domain>.py`.
2. Keep functions async and accept `session: AsyncSession` (and `tenant: TenantContext` where needed).

### Step 3: FastAPI Route in `backend/app/routes/`
1. Add the HTTP endpoint in `backend/app/routes/<domain>.py`.
2. Inject the appropriate dependencies:
   - `user: AuthenticatedUser = Depends(get_current_user)`
   - `session: AsyncSession = Depends(get_tenant_session)` (for tenant data) or `Depends(get_control_session)` (for control plane data).
3. If the endpoint mutates state or accesses PHI, record an audit trail via `await record_audit_event(...)` (`app/utils/audit_logger.py`).
4. If creating a brand-new router file, register it via `app.include_router(...)` in `backend/app/main.py`.

### Step 4: Frontend Service & Workspace Component
1. Add the API call function in `frontend/src/services/<domain>Service.js` (ensuring `Authorization` and `X-Tenant-Key` headers are passed).
2. Wire the UI inside `frontend/src/pages/platform/<domain>/`.
3. If adding a new page route, add the path constant to `frontend/src/constants/routes.js` and register the `<Route>` in `frontend/src/App.js`.

---

## 8. Daily Docker Commands, Testing & Debugging Cheat-Sheet

Because `./backend` is bind-mounted directly into `arc8-backend:/app` and `./frontend/build` is bind-mounted into `arc8-frontend:/usr/share/nginx/html`, your day-to-day workflow is super fast:

### Applying Code Changes
```powershell
# 1. After editing Python files in ./backend/app/:
docker restart arc8-backend

# 2. Tail live FastAPI / Gunicorn logs to debug requests or tracebacks:
docker logs -f --tail 100 arc8-backend

# 3. After editing React files in ./frontend/src/:
# Either build locally on host (immediately updates bind-mounted ./frontend/build):
cd frontend
npm run build
# Or rebuild the frontend container via Docker Compose:
docker compose up -d --build frontend
```

### Running Tests & Migrations Inside Containers
```powershell
# Run the backend pytest suite inside arc8-backend:
docker exec -it arc8-backend pytest

# Run a single backend test file:
docker exec -it arc8-backend pytest tests/test_coding.py -v

# Run Alembic control-plane migrations inside arc8-backend:
docker exec -it arc8-backend alembic upgrade head

# Re-run tenant seeding scripts inside arc8-backend:
docker exec -it arc8-backend python scripts/seed_prominence.py
docker exec -it arc8-backend python scripts/seed_prominence_demo.py
```

### Inspecting PostgreSQL & Redis Directly
```powershell
# Open an interactive psql shell in the Tenant Data Plane DB (prominence_tenant):
docker exec -it arc8-postgres psql -U postgres -d prominence_tenant

# Open an interactive psql shell in the Control Plane DB (arc8_control):
docker exec -it arc8-postgres psql -U postgres -d arc8_control

# Export a fresh backup of the entire PostgreSQL instance:
docker exec arc8-postgres pg_dumpall -c -U postgres > arc8_db_backup_new.sql

# Inspect Redis keys:
docker exec -it arc8-redis redis-cli -a 43cbb42084b9e4a45680d7f6c3fae78321624726b5a7d20d
```
