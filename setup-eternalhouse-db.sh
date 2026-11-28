#!/usr/bin/env bash
# =============================================================================
# EternalHouse: PostgreSQL 16 setup on AWS EC2 (Ubuntu 22.04 / 24.04)
# Installs Postgres, creates the DB + user, and creates all tables.
#
# Usage (on the EC2 instance):
#   chmod +x setup-eternalhouse-db.sh
#   sudo ./setup-eternalhouse-db.sh
#
# Optional overrides:
#   sudo DB_NAME=eternalhouse DB_USER=eternal DB_PASS='MyStrongPass' ./setup-eternalhouse-db.sh
# =============================================================================
set -euo pipefail

if [[ $EUID -ne 0 ]]; then echo "Run with sudo: sudo $0"; exit 1; fi

DB_NAME="${DB_NAME:-eternalhouse}"
DB_USER="${DB_USER:-eternal}"
DB_PASS="${DB_PASS:-$(openssl rand -hex 16)}"
PG_VERSION=16

echo ">>> [1/5] Installing PostgreSQL ${PG_VERSION}..."
export DEBIAN_FRONTEND=noninteractive
apt-get update -y
apt-get install -y curl ca-certificates gnupg lsb-release openssl
install -d /usr/share/postgresql-common/pgdg
curl -fsSL -o /usr/share/postgresql-common/pgdg/apt.postgresql.org.asc https://www.postgresql.org/media/keys/ACCC4CF8.asc
echo "deb [signed-by=/usr/share/postgresql-common/pgdg/apt.postgresql.org.asc] https://apt.postgresql.org/pub/repos/apt $(lsb_release -cs)-pgdg main" \
  > /etc/apt/sources.list.d/pgdg.list
apt-get update -y
apt-get install -y "postgresql-${PG_VERSION}" "postgresql-contrib-${PG_VERSION}" 2>/dev/null \
  || apt-get install -y "postgresql-${PG_VERSION}"

echo ">>> [2/5] Starting PostgreSQL..."
systemctl enable --now postgresql

echo ">>> [3/5] Creating role and database..."
sudo -u postgres psql -v ON_ERROR_STOP=1 <<SQL
DO \$\$
BEGIN
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = '${DB_USER}') THEN
    CREATE ROLE ${DB_USER} LOGIN PASSWORD '${DB_PASS}';
  ELSE
    ALTER ROLE ${DB_USER} WITH LOGIN PASSWORD '${DB_PASS}';
  END IF;
END
\$\$;
SQL
sudo -u postgres psql -tc "SELECT 1 FROM pg_database WHERE datname='${DB_NAME}'" | grep -q 1 \
  || sudo -u postgres createdb -O "${DB_USER}" "${DB_NAME}"
# pgcrypto needs superuser once; the schema's CREATE EXTENSION then becomes a no-op
sudo -u postgres psql -d "${DB_NAME}" -c "CREATE EXTENSION IF NOT EXISTS pgcrypto;"

echo ">>> [4/5] Creating tables..."
cat > /tmp/eternalhouse_schema.sql <<'SCHEMA_EOF'
-- EternalHouse schema (PostgreSQL 16). Idempotent.
CREATE EXTENSION IF NOT EXISTS pgcrypto;

-- D1: Users & Auth Tokens
CREATE TABLE IF NOT EXISTS users (
  id            uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  google_sub    text UNIQUE,
  email         text NOT NULL UNIQUE,
  name          text NOT NULL DEFAULT '',
  picture       text,
  role          text NOT NULL DEFAULT 'customer' CHECK (role IN ('customer','admin')),
  email_verified boolean NOT NULL DEFAULT false,
  created_at    timestamptz NOT NULL DEFAULT now(),
  last_login    timestamptz
);

CREATE TABLE IF NOT EXISTS sessions (
  sid     text PRIMARY KEY,
  sess    jsonb NOT NULL,
  expire  timestamptz NOT NULL
);
CREATE INDEX IF NOT EXISTS sessions_expire_idx ON sessions (expire);

-- D2: Product Catalog
CREATE TABLE IF NOT EXISTS products (
  id            serial PRIMARY KEY,
  record_id     text NOT NULL UNIQUE,
  slug          text NOT NULL UNIQUE,
  name          text NOT NULL,
  brand         text NOT NULL,
  category      text NOT NULL,
  subcategory   text NOT NULL DEFAULT '',
  gender        text NOT NULL DEFAULT 'Unisex',
  price_usd     numeric(10,2) NOT NULL CHECK (price_usd >= 0),
  price_inr     integer NOT NULL CHECK (price_inr BETWEEN 199 AND 499),
  stock         integer NOT NULL DEFAULT 0 CHECK (stock >= 0),
  section       text NOT NULL DEFAULT '',
  demand_signal text NOT NULL DEFAULT '',
  evidence_type text NOT NULL DEFAULT '',
  source        text NOT NULL DEFAULT '',
  source_link   text NOT NULL DEFAULT '',
  year          integer,
  rank          integer NOT NULL DEFAULT 9999,
  active        boolean NOT NULL DEFAULT true,
  created_at    timestamptz NOT NULL DEFAULT now(),
  updated_at    timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS products_cat_idx ON products (category) WHERE active;
CREATE INDEX IF NOT EXISTS products_price_idx ON products (price_inr) WHERE active;
CREATE INDEX IF NOT EXISTS products_rank_idx ON products (rank) WHERE active;

CREATE TABLE IF NOT EXISTS product_media (
  id          serial PRIMARY KEY,
  product_id  integer NOT NULL REFERENCES products(id) ON DELETE CASCADE,
  kind        text NOT NULL CHECK (kind IN ('image','video')),
  url         text NOT NULL,
  position    integer NOT NULL DEFAULT 1,
  alt         text NOT NULL DEFAULT '',
  UNIQUE (product_id, kind, position)
);

-- Editorial archive (iconic looks): reference only, not purchasable
CREATE TABLE IF NOT EXISTS lookbook (
  id        serial PRIMARY KEY,
  record_id text NOT NULL UNIQUE,
  title     text NOT NULL,
  designer  text NOT NULL,
  category  text NOT NULL,
  gender    text NOT NULL DEFAULT '',
  year      integer,
  note      text NOT NULL DEFAULT '',
  source    text NOT NULL DEFAULT '',
  link      text NOT NULL DEFAULT ''
);

-- D3: Shopping Cart
CREATE TABLE IF NOT EXISTS cart_items (
  id         serial PRIMARY KEY,
  owner_key  text NOT NULL,                 -- 'u:<uuid>' or 'a:<session-cart-id>'
  product_id integer NOT NULL REFERENCES products(id) ON DELETE CASCADE,
  qty        integer NOT NULL CHECK (qty BETWEEN 1 AND 10),
  updated_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (owner_key, product_id)
);
CREATE INDEX IF NOT EXISTS cart_owner_idx ON cart_items (owner_key);

-- D4: Orders & Payments
CREATE TABLE IF NOT EXISTS orders (
  id                   uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  order_no             text NOT NULL UNIQUE,
  user_id              uuid NOT NULL REFERENCES users(id),
  status               text NOT NULL DEFAULT 'pending_payment'
                       CHECK (status IN ('pending_payment','paid','processing','shipped','delivered','cancelled')),
  subtotal             integer NOT NULL,
  discount             integer NOT NULL DEFAULT 0,
  shipping             integer NOT NULL DEFAULT 0,
  total                integer NOT NULL,
  coupon               text,
  payment_provider     text NOT NULL DEFAULT 'mock',
  provider_order_id    text,
  provider_payment_id  text,
  ship_to              jsonb NOT NULL DEFAULT '{}',
  created_at           timestamptz NOT NULL DEFAULT now(),
  paid_at              timestamptz
);
CREATE INDEX IF NOT EXISTS orders_user_idx ON orders (user_id, created_at DESC);

CREATE TABLE IF NOT EXISTS order_items (
  id         serial PRIMARY KEY,
  order_id   uuid NOT NULL REFERENCES orders(id) ON DELETE CASCADE,
  product_id integer NOT NULL REFERENCES products(id),
  name       text NOT NULL,
  brand      text NOT NULL,
  price_inr  integer NOT NULL,
  qty        integer NOT NULL
);

-- Email Notification Service outbox
CREATE TABLE IF NOT EXISTS email_outbox (
  id         serial PRIMARY KEY,
  to_email   text NOT NULL,
  subject    text NOT NULL,
  body       text NOT NULL,
  kind       text NOT NULL,
  status     text NOT NULL DEFAULT 'queued',
  error      text,
  created_at timestamptz NOT NULL DEFAULT now(),
  sent_at    timestamptz
);
SCHEMA_EOF
PGPASSWORD="${DB_PASS}" psql -h 127.0.0.1 -U "${DB_USER}" -d "${DB_NAME}" -v ON_ERROR_STOP=1 -f /tmp/eternalhouse_schema.sql
rm -f /tmp/eternalhouse_schema.sql

echo ">>> [5/5] Verifying..."
PGPASSWORD="${DB_PASS}" psql -h 127.0.0.1 -U "${DB_USER}" -d "${DB_NAME}" -c '\dt'

cat <<DONE

=============================================================
 DONE. Put this in backend/.env on this server:

 DATABASE_URL=postgres://${DB_USER}:${DB_PASS}@127.0.0.1:5432/${DB_NAME}

 Then:  cd backend && npm run seed && npm start
 (Postgres listens on localhost only, so it is not exposed to the internet.)
=============================================================
DONE
