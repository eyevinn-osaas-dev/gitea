#!/bin/bash
set -e

# OSC-specific environment variable mappings

# An optional OSC option that was not sent still arrives as an empty variable: treat empty as unset
for v in DISABLE_REGISTRATION ADMIN_USERNAME ADMIN_PASSWORD; do
    if [ -z "${!v}" ]; then unset "$v"; fi
done

# Map PORT to HTTP_PORT for Gitea configuration
export HTTP_PORT="${PORT:-3000}"

# Map OSC_HOSTNAME to DOMAIN and ROOT_URL if set
if [ -n "$OSC_HOSTNAME" ]; then
    export DOMAIN="${DOMAIN:-$OSC_HOSTNAME}"
    export ROOT_URL="${ROOT_URL:-https://$OSC_HOSTNAME/}"
fi

# Parse DATABASE_URL if set (format: postgres://user:pass@host:port/dbname or mysql://user:pass@host:port/dbname)
if [ -n "$DATABASE_URL" ]; then
    # Extract the protocol/db type
    proto="${DATABASE_URL%%://*}"
    case "$proto" in
        postgres|postgresql)
            export DB_TYPE="${DB_TYPE:-postgres}"
            ;;
        mysql)
            export DB_TYPE="${DB_TYPE:-mysql}"
            ;;
        sqlite|sqlite3)
            export DB_TYPE="${DB_TYPE:-sqlite3}"
            ;;
        *)
            echo "Warning: Unknown database type in DATABASE_URL: $proto"
            ;;
    esac

    # Remove protocol prefix
    url_without_proto="${DATABASE_URL#*://}"

    # Check if there are credentials (contains @)
    if [[ "$url_without_proto" == *"@"* ]]; then
        # Extract credentials part (before @)
        credentials="${url_without_proto%%@*}"
        # Extract host and path part (after @)
        host_and_path="${url_without_proto#*@}"

        # Split credentials into user and password
        if [[ "$credentials" == *":"* ]]; then
            export DB_USER="${DB_USER:-${credentials%%:*}}"
            export DB_PASSWD="${DB_PASSWD:-${credentials#*:}}"
        else
            export DB_USER="${DB_USER:-$credentials}"
        fi
    else
        host_and_path="$url_without_proto"
    fi

    # Extract database name (after /)
    if [[ "$host_and_path" == *"/"* ]]; then
        host_and_port="${host_and_path%%/*}"
        db_name_and_params="${host_and_path#*/}"
        # Remove query parameters if present
        db_name="${db_name_and_params%%\?*}"
        export DB_NAME="${DB_NAME:-$db_name}"
    else
        host_and_port="$host_and_path"
    fi

    # Set DB_HOST (includes port if specified)
    export DB_HOST="${DB_HOST:-$host_and_port}"
fi

# Create data directories if they don't exist (needed when volume is mounted)
mkdir -p /data/gitea/conf /data/gitea/log /data/git
chown -R ${USER}:git /data/gitea /data/git 2>/dev/null || true

# Create config if it doesn't exist
if [ ! -f ${GITEA_CUSTOM}/conf/app.ini ]; then
    mkdir -p ${GITEA_CUSTOM}/conf

    # In OSC context, always lock installation since we configure
    # everything programmatically via the API. Without this, Gitea
    # shows an interactive installation wizard and the API is unavailable.
    INSTALL_LOCK=${INSTALL_LOCK:-"true"}

    # Generate a random SECRET_KEY if not provided
    if [ -z "$SECRET_KEY" ]; then
        SECRET_KEY=$(head -c 32 /dev/urandom | base64 | tr -d '=+/' | head -c 32)
    fi

    # Substitute the environment variables in the template
    APP_NAME=${APP_NAME:-"Gitea: Git with a cup of tea"} \
    RUN_MODE=${RUN_MODE:-"prod"} \
    DOMAIN=${DOMAIN:-"localhost"} \
    SSH_DOMAIN=${SSH_DOMAIN:-"localhost"} \
    HTTP_PORT=${HTTP_PORT} \
    ROOT_URL=${ROOT_URL:-""} \
    DISABLE_SSH=${DISABLE_SSH:-"true"} \
    SSH_PORT=${SSH_PORT:-"22"} \
    SSH_LISTEN_PORT=${SSH_LISTEN_PORT:-"${SSH_PORT}"} \
    LFS_START_SERVER=${LFS_START_SERVER:-"false"} \
    DB_TYPE=${DB_TYPE:-"sqlite3"} \
    DB_HOST=${DB_HOST:-"localhost:3306"} \
    DB_NAME=${DB_NAME:-"gitea"} \
    DB_USER=${DB_USER:-"root"} \
    DB_PASSWD=${DB_PASSWD:-""} \
    INSTALL_LOCK=${INSTALL_LOCK} \
    DISABLE_REGISTRATION=${DISABLE_REGISTRATION:-"false"} \
    REQUIRE_SIGNIN_VIEW=${REQUIRE_SIGNIN_VIEW:-"false"} \
    SECRET_KEY=${SECRET_KEY} \
    envsubst < /etc/templates/app.ini > ${GITEA_CUSTOM}/conf/app.ini

    chown ${USER}:git ${GITEA_CUSTOM}/conf/app.ini
fi

# Ensure correct ownership
chown -R ${USER}:git /data/gitea /app/gitea /data/git 2>/dev/null || true
chmod 0755 /data/gitea /app/gitea /data/git

# Closed registration and first admin (osaas-deploy-manager#2601).
# DISABLE_REGISTRATION is applied to app.ini on every start. The admin pair is used only
# while the instance has no user. Never leave registration open when it is asked to be closed,
# and never close it on an instance that has no admin: exit non-zero instead.
GITEA_BIN=/app/gitea/gitea
if [ -n "$DISABLE_REGISTRATION" ]; then
    case "$DISABLE_REGISTRATION" in true|false) ;; *) echo "osc-entrypoint: DISABLE_REGISTRATION must be true or false"; exit 1 ;; esac
    if grep -q '^DISABLE_REGISTRATION' ${GITEA_CUSTOM}/conf/app.ini; then
        sed -i "s/^DISABLE_REGISTRATION.*/DISABLE_REGISTRATION = ${DISABLE_REGISTRATION}/" ${GITEA_CUSTOM}/conf/app.ini
    elif grep -q '^\[service\]' ${GITEA_CUSTOM}/conf/app.ini; then
        sed -i "/^\[service\]/a DISABLE_REGISTRATION = ${DISABLE_REGISTRATION}" ${GITEA_CUSTOM}/conf/app.ini
    else
        printf '\n[service]\nDISABLE_REGISTRATION = %s\n' "${DISABLE_REGISTRATION}" >> ${GITEA_CUSTOM}/conf/app.ini
    fi
fi
if [ -n "$DISABLE_REGISTRATION" ] || [ -n "$ADMIN_USERNAME$ADMIN_PASSWORD" ]; then
    su-exec ${USER} $GITEA_BIN migrate || { echo "osc-entrypoint: database migration failed"; exit 1; }
    # A failing list must stop the start: reading "no user" from an error would create an admin on a used instance
    user_list=$(su-exec ${USER} $GITEA_BIN admin user list) || { echo "osc-entrypoint: listing users failed"; exit 1; }
    user_rows=$(printf '%s\n' "$user_list" | grep -cE '^[0-9]+[[:space:]]' || true)
    if [ "${user_rows:-0}" -eq 0 ]; then
        if [ -n "$ADMIN_USERNAME" ] && [ -n "$ADMIN_PASSWORD" ]; then
            su-exec ${USER} $GITEA_BIN admin user create --admin --username "$ADMIN_USERNAME" --password "$ADMIN_PASSWORD" \
                --email "${ADMIN_USERNAME}@localhost" --must-change-password=false >/dev/null \
                || { echo "osc-entrypoint: creating the admin user failed"; exit 1; }
        elif [ "$DISABLE_REGISTRATION" = "true" ]; then
            echo "osc-entrypoint: DisableRegistration is true, the instance has no user and no admin was given: set the AdminUsername and AdminPassword options"
            exit 1
        fi
    fi
fi
unset ADMIN_PASSWORD

# Run gitea as git user
cd /app/gitea
exec su-exec ${USER} /app/gitea/gitea web
