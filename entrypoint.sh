#!/bin/sh
set -e

APP_DIR=/var/www/html
CONFIG_DIR="$APP_DIR/config"

# Only two modes are supported by SLiMS. Anything else falls back to production.
case "${ENV}" in
    development) ;;
    *) ENV=production ;;
esac
export ENV

# Write env.php and database.php from environment variables. Values are encoded
# with var_export so quotes or backslashes in a password cannot break the file.
# Nothing from these files is printed to the log.
umask 027
php <<'PHP'
<?php
$configDir = '/var/www/html/config';
$env = getenv('ENV');

$envFile = "<?php\n"
    . '$env = ' . var_export($env, true) . ";\n"
    . '$conditional_environment = ' . var_export($env, true) . ";\n"
    . "\$based_on_ip = false;\n"
    . "\$range_ip = [''];\n";
file_put_contents($configDir . '/env.php', $envFile);

$database = [
    'default_profile' => 'SLiMS',
    'proxy' => false,
    'nodes' => [
        'SLiMS' => [
            'host' => (string) getenv('DB_HOST'),
            'database' => (string) getenv('DB_NAME'),
            'port' => (string) (getenv('DB_PORT') ?: '3306'),
            'username' => (string) getenv('DB_USER'),
            'password' => (string) getenv('DB_PASS'),
            'options' => [
                'storage_engine' => 'MyISAM'
            ]
        ]
    ]
];
file_put_contents($configDir . '/database.php', "<?php\nreturn " . var_export($database, true) . ";\n");
PHP
umask 022
chown root:www-data "$CONFIG_DIR/env.php" "$CONFIG_DIR/database.php"
chmod 0640 "$CONFIG_DIR/env.php" "$CONFIG_DIR/database.php"
echo "Configuration written: config/env.php (ENV=${ENV}), config/database.php"

# SLiMS creates these from the samples at runtime, but config/ is not writable
# by www-data, which turns every request into HTTP 500. Create them here.
for name in csp auth; do
    if [ ! -f "$CONFIG_DIR/$name.php" ] && [ -f "$CONFIG_DIR/$name.sample.php" ]; then
        cp "$CONFIG_DIR/$name.sample.php" "$CONFIG_DIR/$name.php"
        echo "Configuration created from sample: config/$name.php"
    fi
done

# Behind the WAF the container only sees plain HTTP, and SLiMS ignores
# X-Forwarded-Proto, so absolute URLs (OAI-PMH, redirects, share links) would
# use http://. FORCE_HTTPS=1 makes SLiMS build https:// URLs.
case "${FORCE_HTTPS}" in
    1|true)
        printf "<?php\nreturn ['base' => '', 'force_https' => true];\n" > "$CONFIG_DIR/url.php"
        echo "Configuration written: config/url.php (force_https)"
        # Session and remember_me cookies only over HTTPS. Logging in directly over
        # http://127.0.0.1:8881 stops working; log in through the domain.
        echo "session.cookie_secure = 1" > /usr/local/etc/php/conf.d/zz-https.ini
        echo "Configuration written: php conf.d/zz-https.ini (session.cookie_secure)"
        ;;
esac

# E-mail (overdue and due date notices). config/ is not a volume and is not
# writable by www-data, so the "E-Mail Setting" page cannot save. When SMTP_HOST
# is set, config/mail.php is written from SMTP_* instead. The password is not logged.
if [ -n "${SMTP_HOST:-}" ]; then
    umask 027
    php <<'PHP'
<?php
$from = (string) getenv('SMTP_USER');
$fromName = (string) (getenv('MAIL_FROM_NAME') ?: 'SLiMS');
$replyTo = (string) getenv('MAIL_REPLY_TO');
$mail = [
    'debug' => 0,
    'SMTPSecure' => (string) (getenv('SMTP_SECURE') ?: 'ssl'),
    'enable' => true,
    'server' => (string) getenv('SMTP_HOST'),
    'server_port' => (int) (getenv('SMTP_PORT') ?: 465),
    'auth_enable' => true,
    'auth_username' => $from,
    'auth_password' => (string) getenv('SMTP_PASS'),
    'from' => $from,
    'from_name' => $fromName,
    'with_reply_to' => $replyTo === '' ? 0 : 1,
    'reply_to' => $replyTo === '' ? $from : $replyTo,
    'reply_to_name' => $fromName,
];
file_put_contents('/var/www/html/config/mail.php', "<?php\nreturn " . var_export($mail, true) . ";\n");
PHP
    umask 022
    chown root:www-data "$CONFIG_DIR/mail.php"
    chmod 0640 "$CONFIG_DIR/mail.php"
    echo "Configuration written: config/mail.php (${SMTP_HOST}:${SMTP_PORT:-465})"
fi

# The files volume keeps whatever the first image put in it, so member card
# templates (PHP code) would never be updated and stay writable by www-data.
# Refresh them from this image and keep them root-owned. Extra files added to
# the volume, such as a custom logo, are kept.
mkdir -p "$APP_DIR/files/membercard"
cp -a /usr/src/slims-membercard/. "$APP_DIR/files/membercard/"
chown -R root:root "$APP_DIR/files/membercard"
chmod -R go-w "$APP_DIR/files/membercard"

# Behind Cloudflare Tunnel or the WAF every request comes from the proxy. Take
# the client IP from TRUSTED_PROXY_HEADER (CF-Connecting-IP for the tunnel,
# X-Forwarded-For for the WAF), but only from the trusted proxy address, so the
# header cannot be spoofed through the published HTTP port.
REMOTEIP_CONF=/etc/apache2/conf-enabled/zz-remoteip.conf
TRUSTED_PROXY_HEADER="${TRUSTED_PROXY_HEADER:-CF-Connecting-IP}"
case "${TRUSTED_PROXY_HEADER}" in
    *[!A-Za-z0-9-]*|"")
        echo "ERROR: TRUSTED_PROXY_HEADER must be a header name, got: ${TRUSTED_PROXY_HEADER}" >&2
        exit 1
        ;;
esac
case "${TRUSTED_PROXY}" in
    "") rm -f "$REMOTEIP_CONF" ;;
    *[!0-9A-Fa-f.:/\ ]*)
        echo "ERROR: TRUSTED_PROXY must be IP addresses or CIDR ranges, got: ${TRUSTED_PROXY}" >&2
        exit 1
        ;;
    *)
        printf 'RemoteIPHeader %s\nRemoteIPInternalProxy %s\n' "$TRUSTED_PROXY_HEADER" "$TRUSTED_PROXY" > "$REMOTEIP_CONF"
        echo "Client IP taken from ${TRUSTED_PROXY_HEADER} when sent by: ${TRUSTED_PROXY}"
        ;;
esac

# Wait for the database, but not forever.
DB_WAIT_TIMEOUT="${DB_WAIT_TIMEOUT:-120}"
echo "Waiting for database (timeout ${DB_WAIT_TIMEOUT}s)..."
waited=0
until php -r "
mysqli_report(MYSQLI_REPORT_OFF);
\$conn = @new mysqli(getenv('DB_HOST'), getenv('DB_USER'), getenv('DB_PASS'), getenv('DB_NAME'), (int)(getenv('DB_PORT') ?: 3306));
exit(\$conn->connect_error ? 1 : 0);
" 2>/dev/null; do
    if [ "$waited" -ge "$DB_WAIT_TIMEOUT" ]; then
        echo "ERROR: database not reachable after ${DB_WAIT_TIMEOUT}s. Check DB_HOST, DB_USER, DB_PASS and DB_NAME." >&2
        exit 1
    fi
    sleep 2
    waited=$((waited + 2))
done
echo "Database is ready."

# Randomize the admin password while it still has the public default hash from
# install/senayan.sql. Checked against the database (not a flag file in the files
# volume) so a fresh database volume is always rotated.
ADMIN_PASS=$(openssl rand -base64 12 | tr -dc 'A-Za-z0-9' | head -c 16)
export ADMIN_PASS
rc=0
php -r "
\$conn = new mysqli(getenv('DB_HOST'), getenv('DB_USER'), getenv('DB_PASS'), getenv('DB_NAME'), (int)(getenv('DB_PORT') ?: 3306));
\$default = '\$2y\$10\$pG0dqMrd2r39zRTSFSyp8.Z7sMy4cY7s/18UDQsV50Vn0TnR6UORm';
\$stmt = \$conn->prepare('UPDATE user SET passwd=? WHERE username=? AND passwd=?');
\$hash = password_hash(getenv('ADMIN_PASS'), PASSWORD_BCRYPT);
\$user = 'admin';
\$stmt->bind_param('sss', \$hash, \$user, \$default);
\$stmt->execute();
exit(\$stmt->affected_rows > 0 ? 0 : 3);
" || rc=$?

if [ "$rc" -ne 0 ] && [ "$rc" -ne 3 ]; then
    echo "ERROR: admin password check failed (exit $rc). Is the SLiMS schema loaded in $DB_NAME?" >&2
    exit 1
fi

if [ "$rc" -eq 0 ]; then
    echo ""
    echo "========================================================"
    echo "  SLIMS FIRST-TIME SETUP - ADMIN CREDENTIALS"
    echo "  Username : admin"
    echo "  Password : ${ADMIN_PASS}"
    echo "  Please change your password immediately after login!"
    echo "========================================================"
    echo ""
else
    echo "Admin password already initialized, skipping."
fi
unset ADMIN_PASS

# Start the PHP application
exec "$@"
