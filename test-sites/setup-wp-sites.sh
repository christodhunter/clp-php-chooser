#!/usr/bin/env bash
# Creates the baseline WordPress test sites (PHP 8.2, 8.3, 8.5) in the clp-test container. Safe to re-run.
# Run from the host (./test-sites/setup-wp-sites.sh) or as root inside the container. Contains no secrets:
# random passwords are generated once and kept in test-sites/credentials.txt (mode 600, ignored by git/docker).
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
if ! command -v clpctl >/dev/null 2>&1; then
  exec docker exec clp-test bash /workspace/test-sites/setup-wp-sites.sh "$@"
fi
[ "$(id -u)" = 0 ] || { echo "Run as root." >&2; exit 4; }

export TERM=dumb
PORT=8444   # host port published for the container's 443 (docker-compose.yml)
CREDS="$here/credentials.txt"
umask 077
[ -f "$CREDS" ] || printf '# Local test accounts only (clp-test). Do not commit.\n' > "$CREDS"
chmod 600 "$CREDS"

# secret <key>: value from the credentials file, generated on first use
secret() {
  local v
  v=$(sed -n "s/^$1=//p" "$CREDS" | head -1)
  if [ -z "$v" ]; then
    v="$(head -c 64 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 24)-aA1"
    printf '%s=%s\n' "$1" "$v" >> "$CREDS"
  fi
  printf '%s' "$v"
}
note() { grep -q "^$1=" "$CREDS" || printf '%s=%s\n' "$1" "$2" >> "$CREDS"; }

for ver in 8.2 8.3 8.5; do
  id="wp${ver/./}"
  domain="$id.localhost"
  url="https://$domain:$PORT"
  root="/home/$id/htdocs/$domain"
  vhost="/etc/nginx/sites-enabled/$domain.conf"
  echo "== $domain (PHP $ver)"
  note "${id}_url" "$url/"
  note "${id}_wp_admin_user" "admin"
  note "${id}_db_name" "$id"
  note "${id}_db_user" "$id"
  note "${id}_site_user" "$id"
  site_pw=$(secret "${id}_site_password")
  db_pw=$(secret "${id}_db_password")
  admin_pw=$(secret "${id}_wp_admin_password")
  as_site() { sudo -u "$id" -H "/usr/bin/php$ver" /usr/bin/wp --path="$root" "$@"; }

  [ -f "$vhost" ] || clpctl site:add:php --domainName="$domain" --phpVersion="$ver" --vhostTemplate=WordPress \
    --siteUser="$id" --siteUserPassword="$site_pw"
  MYSQL_PWD="$db_pw" mysql -h127.0.0.1 -u"$id" "$id" -e '' 2>/dev/null || clpctl db:add --domainName="$domain" --databaseName="$id" \
    --databaseUserName="$id" --databaseUserPassword="$db_pw"

  # Keep the non-standard host port in the Host header and redirects.
  cp "$vhost" /tmp/vhost.bak
  sed -i \
    -e 's/proxy_set_header Host \$host;/proxy_set_header Host $http_host;/' \
    -e 's/proxy_set_header X-Forwarded-Host \$host;/proxy_set_header X-Forwarded-Host $http_host;/' \
    -e "s|rewrite ^ https://\$host\$request_uri permanent;|rewrite ^ https://\$host:$PORT\$request_uri permanent;|" \
    -e 's|rewrite /wp-admin\$ https://\$host\$uri permanent;|rewrite /wp-admin$ https://$http_host$uri/ permanent;|' \
    "$vhost"
  grep -q 'absolute_redirect off;' "$vhost" || sed -i 's/^\(\s*\)listen 8080;/\1absolute_redirect off;\n\1listen 8080;/' "$vhost"
  grep -q 'fastcgi_param HTTP_HOST' "$vhost" ||
    sed -i 's/^\(\s*\)fastcgi_param SERVER_PORT 443;/&\n\1fastcgi_param HTTP_HOST $http_host;/' "$vhost"
  if nginx -t >/dev/null 2>&1; then systemctl reload nginx
  else cp /tmp/vhost.bak "$vhost"; echo "nginx -t failed for $vhost" >&2; exit 1; fi

  [ -f "$root/wp-includes/version.php" ] || as_site core download --force
  [ -f "$root/wp-config.php" ] || printf '%s\n' "$db_pw" |
    as_site config create --dbname="$id" --dbuser="$id" --dbhost=127.0.0.1 --prompt=dbpass >/dev/null
  as_site core is-installed 2>/dev/null || printf '%s\n' "$admin_pw" |
    as_site core install --url="$url" --title="PHP $ver test site" --admin_user=admin \
      --admin_email="admin@$domain.test" --skip-email --prompt=admin_password >/dev/null

  install -d -o "$id" -g "$id" -m 755 "$root/wp-content/mu-plugins"
  cat > "$root/wp-content/mu-plugins/clp-test.php" <<PHP
<?php
/* Test-site helpers, written by test-sites/setup-wp-sites.sh */
add_action('wp_footer', function () {
    echo '<p style="text-align:center">Running PHP ' . esc_html(PHP_VERSION) . '</p>';
});
// The public port is only published on the Docker host: send loopback requests to nginx on 443.
add_action('http_api_curl', function (\$handle) {
    curl_setopt(\$handle, CURLOPT_CONNECT_TO, array('$domain:$PORT:127.0.0.1:443'));
});
PHP
  chown "$id:$id" "$root/wp-content/mu-plugins/clp-test.php"
  chmod 644 "$root/wp-content/mu-plugins/clp-test.php"
  as_site option update home "$url" >/dev/null
  as_site option update siteurl "$url" >/dev/null
  as_site rewrite structure '/%postname%/' >/dev/null
  as_site eval '$r = wp_remote_get(home_url("/"), array("sslverify" => false)); echo "loopback: ", is_wp_error($r) ? $r->get_error_message() : wp_remote_retrieve_response_code($r), "\n";'
done
echo "Done. Credentials: test-sites/credentials.txt"
