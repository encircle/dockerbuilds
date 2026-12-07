#!/bin/bash

function env_sub()
{
  envsubst '${SITE},${WEBROOT},${FPM_HOST},${ENDPOINT}' < /etc/nginx/conf.d/default.conf > /tmp/default.conf && mv /tmp/default.conf /etc/nginx/conf.d/default.conf
}

function htpasswd()
{
  echo "$HTPASS" > /etc/nginx/.htpasswd
}

function log_permissions()
{
  touch /var/log/nginx/access.log
  touch /var/log/nginx/error.log
  touch /var/log/nginx/modsec_audit.log
  chown :10013 /var/log/nginx/*.log
  chmod 640 /var/log/nginx/*.log
}

function basic_auth_whitelist()
{
  whitelist_file=/etc/nginx/conf.d/ip-whitelist.conf.include
  echo '' > $whitelist_file
  for ip in $(env | grep IP_WHITELIST | awk -F '=' '{print $2}'); do
    echo "allow $ip;" >> $whitelist_file
  done
}

function modsec()
{
  envsubst '${MODSEC_ENGINE_MODE}' < /etc/nginx/modsec/modsecurity.conf > /tmp/modsecurity.conf \
    && mv /tmp/modsecurity.conf /etc/nginx/modsec/modsecurity.conf
}

function csp()
{
  # Content-Security-Policy. NGINX_CSP unset or empty keeps the fixed value
  # this image has always sent, so every consumer that does not set it is
  # unaffected. Do not put a double quote in the value: it closes the
  # add_header string and nginx will not start.
  export NGINX_CSP="${NGINX_CSP:-frame-ancestors 'self';}"

  # headers.conf can be turned off through DISABLE_CONF, which custom_errors
  # renames to .disabled, so only substitute when the file is there. main()
  # runs with set -e and a missing file would stop the container.
  headers_file=/etc/nginx/hardening.d/headers.conf

  # A site can bind-mount its own headers.conf over this path. A bind-mounted
  # file cannot be renamed over (mv fails with "Resource busy"), and writing
  # into a mounted file changes the file on the host. So only substitute when
  # the placeholder is present, and write into the file instead of using mv.
  if [ -f "$headers_file" ] && grep -q '\${NGINX_CSP}' "$headers_file"; then
    envsubst '${NGINX_CSP}' < "$headers_file" > /tmp/headers.conf \
      && cat /tmp/headers.conf > "$headers_file" \
      || echo "WARNING: could not substitute NGINX_CSP in $headers_file (read-only mount?)"
    rm -f /tmp/headers.conf
  fi
}

function custom_errors()
{
  conf_dir=/etc/nginx/hardening.d

  # Undisable everything by default
  for conf_file in "$conf_dir"/*.disabled; do
    [ -e "$conf_file" ] || continue
    mv "$conf_file" "${conf_file%.disabled}.conf"
  done

  # Disable file1.conf file2.conf file3.conf in $DISABLE_CONF variable
  files=$(env | grep DISABLE_CONF | awk -F '=' '{print $2}')
  for conf_file in ${files//,/}; do
    conf_file=${conf_dir}/${conf_file%.conf}
    mv ${conf_file}.conf ${conf_file}.disabled
  done
}

function get_cloudflare_ips() {
  conf_file=/etc/nginx/conf.d/cloudflare.conf

  ipv4=$(curl -sf --max-time 10 https://www.cloudflare.com/ips-v4 || true)
  ipv6=$(curl -sf --max-time 10 https://www.cloudflare.com/ips-v6 || true)

  if [ -z "$ipv4" ]; then
    echo "WARNING: Failed to fetch Cloudflare IPv4 addresses, skipping cloudflare.conf"
    return
  fi

  echo '# Cloudflare IP addresses' > $conf_file

  for ip in $ipv4; do
    echo "set_real_ip_from $ip;" >> $conf_file
  done

  echo '' >> $conf_file

  for ip in $ipv6; do
    echo "set_real_ip_from $ip;" >> $conf_file
  done

  echo '' >> $conf_file

  echo "real_ip_header CF-Connecting-IP;" >> $conf_file
}

function setup_cache() {
  server_include=/etc/nginx/conf.d/cache-server.conf.include
  location_include=/etc/nginx/conf.d/cache-location.conf.include

  # Always emit $skip_cache bypass logic so the cloudflare_cc map works regardless
  # of whether nginx's internal fastcgi cache is on or off.
  cat > $server_include << 'EOF'
set $skip_cache 0;

if ($request_method = POST) { set $skip_cache 1; }
if ($query_string != "")    { set $skip_cache 1; }

# WordPress, Drupal, CiviCRM admin/dynamic paths
if ($request_uri ~* "/wp-admin/|/wp-login.php|/xmlrpc.php|wp-cron.php|/admin/|/user/login|/user/register|/cron.php|/install.php|/update.php|/civicrm/") {
    set $skip_cache 1;
}

# WordPress session cookies — anchored to cookie name to avoid matching inside cookie values
if ($http_cookie ~* "(^|;\s*)wordpress_logged_in") { set $skip_cache 1; }
if ($http_cookie ~* "(^|;\s*)wordpress_[a-f0-9]{32}") { set $skip_cache 1; }
if ($http_cookie ~* "(^|;\s*)wp-postpass") { set $skip_cache 1; }
if ($http_cookie ~* "(^|;\s*)comment_author") { set $skip_cache 1; }

# Drupal session cookies — anchored to cookie name
if ($http_cookie ~* "(^|;\s*)SESS[a-z0-9]+") { set $skip_cache 1; }
if ($http_cookie ~* "(^|;\s*)SSESS[a-z0-9]+") { set $skip_cache 1; }
EOF

  # fastcgi.conf leaves the cache off at http level, so it is only ever on in a
  # location that includes this file with NGINX_CACHE_ENABLED=true. The
  # application's Cache-Control is hidden here, and not at http level, because
  # this is where nginx sets its own.
  if [ "${NGINX_CACHE_ENABLED:-false}" = "true" ]; then
    cat > $location_include << 'EOF'
fastcgi_cache microcache;
fastcgi_cache_bypass $skip_cache;
fastcgi_no_cache     $skip_cache;
fastcgi_hide_header Cache-Control;
add_header X-FastCGI-Cache $upstream_cache_status always;
add_header Cache-Control $cloudflare_cc always;
EOF
  else
    echo 'fastcgi_cache off;' >> $server_include
    cat > $location_include << 'EOF'
fastcgi_hide_header Cache-Control;
add_header Cache-Control $cloudflare_cc always;
EOF
  fi

  # Security headers must be repeated here because any add_header in a location
  # block suppresses all add_header directives from the parent server block.
  cat >> $location_include << 'EOF'
add_header Strict-Transport-Security "max-age=31536000; includeSubDomains; preload" always;
add_header X-Frame-Options SAMEORIGIN always;
add_header X-Content-Type-Options "nosniff" always;
EOF

  # Outside the quoted heredoc, so the shell expands NGINX_CSP. The other
  # five headers stay inside it because that block must not expand
  # $upstream_cache_status or $cloudflare_cc. csp() runs before this and
  # exports the default, so the fallback here only covers a direct call.
  echo "add_header Content-Security-Policy \"${NGINX_CSP:-frame-ancestors 'self';}\" always;" >> $location_include

  cat >> $location_include << 'EOF'
add_header Referrer-Policy "strict-origin-when-cross-origin" always;
add_header Permissions-Policy "camera=(), microphone=(), geolocation=(), payment=()" always;
EOF
}

function main() {
  set -e
  env_sub
  htpasswd
  log_permissions
  basic_auth_whitelist
  modsec
  custom_errors
  csp
  setup_cache
  no_cloudflare=${NO_CLOUDFLARE:-False}
  if [ $no_cloudflare = False ]; then
    get_cloudflare_ips
  fi
  nginx -g 'daemon off;'
}

main
