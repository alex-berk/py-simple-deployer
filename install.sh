#! /bin/bash

SETTINGS_FILE="/etc/simpledeploy.env"
SERVICE_FILE="/etc/systemd/system/simpledeploy.service"
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

function fail() {
	echo "$1" >&2
	exit 1
}

function find_python() {
	# expects a version condition and a list of executables to try
	condition=$1
	shift
	for name in "$@"; do
		if "$name" -c "import sys; sys.exit(not ($condition))" 2>/dev/null; then
			command -v "$name"
			return
		fi
	done
	return 1
}

function get_user_input() {
	# expects prompt text and default value; with --yes returns the default without asking
	if [ -n "$USE_SAVED" ]; then
		echo "$2"
		return
	fi
	read -r -p "$1${2:+ [$2]}: " inp
	echo "${inp:-$2}"
}

function setting() {
	# prints a line for the settings file, which is read by both systemd and bash
	printf "%s='%s'\n" "$1" "$2"
}

function is_healthy() {
	"$PYTHON_EXECUTABLE" - "$HOST" "$PORT" 2>/dev/null <<-END
	import sys
	try:
	    from http.client import HTTPConnection
	except ImportError:
	    from httplib import HTTPConnection
	connection = HTTPConnection(sys.argv[1], int(sys.argv[2]), timeout=5)
	connection.request("GET", "/")
	sys.exit(connection.getresponse().status != 200)
	END
}

[ "$(id -u)" -eq 0 ] || fail "Please run this script with sudo"

USE_SAVED=""
if [ "$1" = "--yes" ]; then
	[ -f "$SETTINGS_FILE" ] || fail "There are no saved settings. Run install.sh without --yes first"
	USE_SAVED=1
elif [ -n "$1" ]; then
	fail "Usage: $0 [--yes]"
fi

PYTHON_VERSION="3.11"
PROJECTS_DIR="${SCRIPT_DIR%/*}"
SETTINGS_FILENAME="lhs-deployer-settings.json"
HOST="0.0.0.0"
PORT="8069"
REPOS_URL=""
UUID=""
# settings from the previous installation replace the defaults
if [ -f "$SETTINGS_FILE" ]; then
	. "$SETTINGS_FILE"
fi

PYTHON_VERSION=$(get_user_input "Do you want to use python 3 or 2?" "$PYTHON_VERSION")
PROJECTS_DIR=$(get_user_input "Path to the directory with projects" "$PROJECTS_DIR")
SETTINGS_FILENAME=$(get_user_input "Name for the file with deploy settings" "$SETTINGS_FILENAME")
HOST=$(get_user_input "Host" "$HOST")
PORT=$(get_user_input "Port" "$PORT")
REPOS_URL=$(get_user_input "URL to clone missing projects from, like https://github.com/your-name (optional)" "$REPOS_URL")
if [ -z "$UUID" ]; then
	UUID=$(uuidgen 2>/dev/null || cat /proc/sys/kernel/random/uuid)
fi

# systemd versions disagree on how to escape these in the settings file
case "$PROJECTS_DIR$SETTINGS_FILENAME$HOST$PORT$REPOS_URL" in
	*[\'\\]*) fail "Settings can't contain single quotes or backslashes" ;;
esac

VERSIONS_2=("2" "2.7" "two")
if [[ ${VERSIONS_2[@]} =~ $PYTHON_VERSION ]]; then
	PYTHON_VERSION="2.7"
	PYTHON_EXECUTABLE=$(find_python "(2, 7, 7) <= sys.version_info < (3,)" python2.7 python2 python)
else
	PYTHON_VERSION="3.11"
	PYTHON_EXECUTABLE=$(find_python "sys.version_info >= (3, 10)" python3 python3.14 python3.13 python3.12 python3.11 python3.10)
fi
[ -n "$PYTHON_EXECUTABLE" ] || fail "Couldn't find a suitable Python. You need version 3.10 or newer, or 2.7.7 or newer for the 2.7 option"

# the settings include the token, so only root can read them
(umask 077 && {
	setting PYTHON_VERSION "$PYTHON_VERSION"
	setting PROJECTS_DIR "$PROJECTS_DIR"
	setting SETTINGS_FILENAME "$SETTINGS_FILENAME"
	setting HOST "$HOST"
	setting PORT "$PORT"
	setting REPOS_URL "$REPOS_URL"
	setting UUID "$UUID"
} > "$SETTINGS_FILE") && chmod 600 "$SETTINGS_FILE" || fail "Couldn't write $SETTINGS_FILE"

# User=root makes systemd set HOME, which git needs to find the saved credentials.
# On stop the deployer finishes the running deploy, so it gets time for that.
# KillMode=process keeps the apps that were started by deploys running.
cat > "$SERVICE_FILE" <<END || fail "Couldn't write $SERVICE_FILE"
[Unit]
Description=SimpleDeploy Daemon
Wants=network-online.target
After=network-online.target

[Service]
Type=simple
User=root
EnvironmentFile=$SETTINGS_FILE
ExecStart="$PYTHON_EXECUTABLE" "$SCRIPT_DIR/py-simple-deployer-p$PYTHON_VERSION.py"
Restart=on-failure
KillMode=process
TimeoutStopSec=600

[Install]
WantedBy=multi-user.target
END

systemctl daemon-reload
systemctl enable simpledeploy
echo "Starting the service. If a deploy is running, this waits for it to finish (up to 10 minutes)"
systemctl restart simpledeploy
# if the process changes or stops within a few seconds, the deployer is crashing on start
PID=$(systemctl show -p MainPID simpledeploy)
sleep 3
if systemctl is-active --quiet simpledeploy && [ "$PID" = "$(systemctl show -p MainPID simpledeploy)" ] && is_healthy; then
	echo "SimpleDeployer is Running"
	[ -n "$USE_SAVED" ] || echo "Deploy token: $UUID"
else
	fail "Something went wrong... Check the logs with: journalctl -u simpledeploy"
fi
