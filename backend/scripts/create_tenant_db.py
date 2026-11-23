"""Copy to backend/scripts/create_tenant_db.py before building the image.

Creates the tenant database (default: prominence_tenant) on RDS if missing.
RDS only creates arc8_control for you (--db-name), docker/init-db.sh does not run on RDS.
Uses DEFAULT_TENANT_DATABASE_URL to read host/credentials/db name.
"""
import asyncio, os
from urllib.parse import urlsplit
import asyncpg

async def main() -> None:
    u = urlsplit(os.environ["DEFAULT_TENANT_DATABASE_URL"].replace("+asyncpg", ""))
    target = u.path.lstrip("/")
    conn = await asyncpg.connect(host=u.hostname, port=u.port or 5432, user=u.username,
                                 password=u.password, database="postgres", ssl="require")
    try:
        exists = await conn.fetchval("SELECT 1 FROM pg_database WHERE datname=$1", target)
        if not exists:
            await conn.execute(f'CREATE DATABASE "{target}"')
            print(f"created database {target}")
        else:
            print(f"database {target} already exists")
    finally:
        await conn.close()

asyncio.run(main())
