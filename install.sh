#! /bin/bash

if [ "$(id -u)" -ne 0 ]; then
	echo "Please run this script with sudo" >&2
	exit 1
fi

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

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
	# expects prompt text and optional default value
	prompt_text=$1
	default_value=$2
	if [ -n "$default_value" ]; then
		prompt="$prompt_text [$default_value]: "
	else
		prompt="$prompt_text: "
	fi

	read -r -p "$prompt" inp
	if [ -z "$inp" ]; then
		inp=$default_value
	fi
	echo "$inp"
}

PYTHON_VERSION=$(get_user_input "Do you want to use python 3 or 2?" "3.11")
PROJECTS_DIR=$(get_user_input "Path to the directory with projects" "${SCRIPT_DIR%/*}")
SETTINGS_FILENAME=$(get_user_input "Name for the file with deploy settings" "lhs-deployer-settings.json")
HOST=$(get_user_input "Host" "0.0.0.0")
PORT=$(get_user_input "Port" "8069")
SERVICE_FILE="/etc/systemd/system/simpledeploy.service"
# keep the existing token on reinstall, so that clients don't need to be updated
UUID=$(sed -n 's/^Environment="UUID=\(.*\)"$/\1/p' "$SERVICE_FILE" 2>/dev/null)
if [ -z "$UUID" ]; then
	UUID=$(uuidgen 2>/dev/null || cat /proc/sys/kernel/random/uuid)
fi

VERSIONS_2=("2" "2.7" "two")
if [[ ${VERSIONS_2[@]} =~ $PYTHON_VERSION ]]; then
	PYTHON_VERSION="2.7"
	PYTHON_EXECUTABLE=$(find_python "(2, 7, 7) <= sys.version_info < (3,)" python2.7 python2 python)
else
	PYTHON_VERSION="3.11"
	PYTHON_EXECUTABLE=$(find_python "sys.version_info >= (3, 10)" python3 python3.14 python3.13 python3.12 python3.11 python3.10)
fi
if [ -z "$PYTHON_EXECUTABLE" ]; then
	echo "Couldn't find a suitable Python. You need version 3.10 or newer, or 2.7.7 or newer for the 2.7 option" >&2
	exit 1
fi
DEPLOYER_FILE="py-simple-deployer-p$PYTHON_VERSION.py"

SERVICE_FILE_CONTENT="[Unit]
Description=SimpleDeploy Daemon
After=network-online.target
[Service]
Type=simple
Environment=\"PROJECTS_DIR=$PROJECTS_DIR\"
Environment=\"SETTINGS_FILENAME=$SETTINGS_FILENAME\"
Environment=\"HOST=$HOST\"
Environment=\"PORT=$PORT\"
Environment=\"UUID=$UUID\"
ExecStart=\"$PYTHON_EXECUTABLE\" \"$SCRIPT_DIR/$DEPLOYER_FILE\"
Restart=on-failure

[Install]
WantedBy=multi-user.target"

if ! echo "$SERVICE_FILE_CONTENT" > "$SERVICE_FILE"; then
	echo "Couldn't write $SERVICE_FILE" >&2
	exit 1
fi

systemctl daemon-reload
systemctl enable simpledeploy
systemctl restart simpledeploy
# if the process changes or stops within a few seconds, the deployer is crashing on start
PID=$(systemctl show -p MainPID simpledeploy)
sleep 3
if systemctl is-active --quiet simpledeploy && [ "$PID" = "$(systemctl show -p MainPID simpledeploy)" ]; then
	echo "SimpleDeployer is Running"
	echo "Deploy token: $UUID"
else
	echo "Something went wrong... Check the logs with: journalctl -u simpledeploy" >&2
	exit 1
fi
