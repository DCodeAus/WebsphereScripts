#!/bin/bash
#
# discover-setup.sh
# -----------------------------------------------------------------------
# Scans this box's actual WebSphere installation and writes one .conf
# file per JVM it finds - so setup is "run this once" instead of "open
# a text editor and go hunting for paths and port numbers".
#
# It reads values WebSphere already has written to disk:
#   - which profiles and servers exist        (folder names)
#   - each server's SOAP connector port        (serverindex.xml)
#   - whether admin security is switched on    (security.xml)
#
# IMPORTANT: this is best-effort text scanning, not a real WebSphere
# tool - it has not been run against a live WAS 9 box. If it can't find
# a value confidently, it leaves that field as-is (the template default)
# and tells you so, rather than guessing and being wrong. Always check
# the .conf files it writes before relying on them - see the printed
# summary at the end of a run for exactly what it did and didn't find.
#
# What you need first: read access to the WebSphere install (its profiles
#   folder and config files). No credentials are needed.
# What it asks: nothing; it never prompts. Pass WAS_HOME if it can't find
#   the install on its own.
# What it produces: one <server>.conf file per JVM, next to this script.
#   Existing .conf files are never overwritten.
# What to do next: open each .conf file, check it, add credentials and any
#   APP_LIST / smoke test URLs, then run washealthcheck.sh -c <file>.
#
# Usage:
#   ./discover-setup.sh [WAS_HOME]
# WAS_HOME is optional - if not given, a few common install paths are
# tried first.
# -----------------------------------------------------------------------

set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TEMPLATE="${SCRIPT_DIR}/washealthcheck.conf.example"

if [ ! -f "$TEMPLATE" ]; then
  echo "Can't find washealthcheck.conf.example next to this script." >&2
  exit 2
fi

WAS_HOME="${1:-}"
if [ -z "$WAS_HOME" ]; then
  for candidate in /opt/IBM/WebSphere/AppServer /usr/IBM/WebSphere/AppServer /opt/websphere/AppServer; do
    if [ -d "$candidate/profiles" ]; then
      WAS_HOME="$candidate"
      break
    fi
  done
fi

# Fallback: if none of the common install paths matched, look at what's
# actually running instead of guessing further. A live WebSphere JVM is
# launched using WebSphere's own bundled Java (under
# <WAS_HOME>/java/.../bin/java), so that path is sitting right there in
# the running process list - no need to search the filesystem for it.
if [ -z "$WAS_HOME" ]; then
  detected="$(ps -eo args= 2>/dev/null \
    | grep -o '[^ ]*/AppServer/java[^ ]*' \
    | head -n 1 \
    | sed -E 's#(.*/AppServer)/.*#\1#')"
  if [ -n "$detected" ] && [ -d "$detected/profiles" ]; then
    WAS_HOME="$detected"
    echo "No common install path matched - found this from a running WebSphere process instead."
  fi
fi

if [ -z "$WAS_HOME" ] || [ ! -d "$WAS_HOME/profiles" ]; then
  echo "Couldn't find a WebSphere install automatically (checked common" >&2
  echo "install paths and running processes - neither found one)." >&2
  echo "" >&2
  echo "Find it yourself with one of these, then re-run with the path:" >&2
  echo "  ./discover-setup.sh /path/to/WebSphere/AppServer" >&2
  echo "" >&2
  echo "  # Look at a running WebSphere JVM's own command line - the" >&2
  echo "  # install path is right there in it:" >&2
  echo "  ps -ef | grep -i websphere" >&2
  echo "" >&2
  echo "  # Or search common top-level folders directly (bounded depth," >&2
  echo "  # not a full-disk search, but can still take a moment):" >&2
  echo "  find /opt /usr /home -maxdepth 6 -iname serverStatus.sh 2>/dev/null" >&2
  exit 2
fi

echo "Using WAS_HOME: $WAS_HOME"
echo ""

found=0

for profile_dir in "$WAS_HOME"/profiles/*/; do
  [ -d "$profile_dir" ] || continue
  profile_name="$(basename "$profile_dir")"
  servers_dir="${profile_dir}servers"
  [ -d "$servers_dir" ] || continue

  for server_dir in "$servers_dir"/*/; do
    [ -d "$server_dir" ] || continue
    server_name="$(basename "$server_dir")"
    found=$((found + 1))

    echo "Found JVM: profile=$profile_name server=$server_name"

    # --- SOAP connector port, from serverindex.xml -----------------------
    # serverindex.xml lists every server's ports for a node. We search
    # for this server's block, then the SOAP_CONNECTOR_ADDRESS endpoint
    # inside it, then the port number on that same or the next line.
    # This is a plain-text scan, not real XML parsing - it's deliberately
    # cautious: if the pattern doesn't match cleanly, it gives up rather
    # than risk a wrong port.
    port=""
    cells_dir="${profile_dir}config/cells"
    if [ -d "$cells_dir" ]; then
      serverindex_file="$(find "$cells_dir" -name serverindex.xml 2>/dev/null | head -n 1)"
      if [ -n "$serverindex_file" ] && [ -f "$serverindex_file" ]; then
        port="$(awk -v server="serverName=\"${server_name}\"" '
          $0 ~ server { in_server=1 }
          in_server && /SOAP_CONNECTOR_ADDRESS/ { in_soap=1 }
          in_soap && match($0, /port="[0-9]+"/) {
            print substr($0, RSTART+6, RLENGTH-7)
            exit
          }
          in_server && /<\/serverEntries>/ { in_server=0; in_soap=0 }
        ' "$serverindex_file")"
      fi
    fi

    # --- Admin security on/off, from security.xml -------------------------
    security_enabled=""
    if [ -d "$cells_dir" ]; then
      security_file="$(find "$cells_dir" -maxdepth 2 -name security.xml 2>/dev/null | head -n 1)"
      if [ -n "$security_file" ] && [ -f "$security_file" ]; then
        if grep -q 'enabled="true"' "$security_file"; then
          security_enabled="true"
        elif grep -q 'enabled="false"' "$security_file"; then
          security_enabled="false"
        fi
      fi
    fi

    out_conf="${SCRIPT_DIR}/${server_name}.conf"
    if [ -f "$out_conf" ]; then
      echo "  Skipping - $out_conf already exists (not overwriting)."
      echo ""
      continue
    fi

    cp "$TEMPLATE" "$out_conf"

    # "-i.bak" (with the backup suffix stuck directly to -i, no space)
    # works the same way on both GNU sed (RHEL) and BSD sed (macOS) -
    # unlike bare "-i", which needs a suffix argument on macOS but not
    # on Linux. We delete the .bak file right after.
    sed -i.bak \
      -e "s#^WAS_HOME=.*#WAS_HOME=\"$WAS_HOME\"#" \
      -e "s#^PROFILE_HOME=.*#PROFILE_HOME=\"\${WAS_HOME}/profiles/${profile_name}\"#" \
      -e "s#^SERVER_NAME=.*#SERVER_NAME=\"${server_name}\"#" \
      "$out_conf"
    rm -f "${out_conf}.bak"

    if [ -n "$port" ]; then
      # Delimiter is "|" here, not "#" - the replacement text itself
      # contains a "#" (it's a shell comment), which would otherwise be
      # misread as the end of the sed command.
      sed -i.bak -e "s|^WSADMIN_PORT=.*|WSADMIN_PORT=\"${port}\"             # auto-detected by discover-setup.sh|" "$out_conf"
      rm -f "${out_conf}.bak"
      echo "  SOAP port: $port"
    else
      echo "  SOAP port: could not auto-detect - check WSADMIN_PORT in $out_conf"
    fi

    if [ -n "$security_enabled" ]; then
      sed -i.bak -e "s|^SECURITY_ENABLED=.*|SECURITY_ENABLED=\"${security_enabled}\"       # auto-detected by discover-setup.sh|" "$out_conf"
      rm -f "${out_conf}.bak"
      echo "  Admin security: $security_enabled"
    else
      echo "  Admin security: could not auto-detect - check SECURITY_ENABLED in $out_conf"
    fi

    echo "  Wrote $out_conf"
    echo ""
  done
done

if [ "$found" -eq 0 ]; then
  echo "No servers found under $WAS_HOME/profiles/*/servers/." >&2
  exit 2
fi

echo "Done - $found JVM(s) found."
if [ "$found" -eq 1 ]; then
  echo "Run:  ./washealthcheck.sh -c <the .conf file above>"
else
  echo "Run:  ./washealthcheck-all.sh   (checks every .conf file just written)"
fi
echo ""
echo "Still review each .conf file before relying on it - this fills in what"
echo "it could confidently find on disk. Credentials, APP_LIST, smoke test"
echo "URLs, and the error-detection pattern still need your input (each has"
echo "comments in the file explaining what to put there)."
