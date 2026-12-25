#! /bin/bash

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

if [ "$(id -u)" -ne 0 ]; then
	echo "Please run this script with sudo" >&2
	exit 1
fi
if [ ! -f /etc/simpledeploy.env ]; then
	echo "SimpleDeployer is not installed. Run install.sh first" >&2
	exit 1
fi

function repo_git() {
	# runs git as the owner of the repo, to use their credentials and keep the files theirs
	owner=$(stat -c %U "$SCRIPT_DIR")
	if [ "$owner" = "root" ]; then
		git -C "$SCRIPT_DIR" "$@"
	else
		sudo -H -u "$owner" git -C "$SCRIPT_DIR" "$@"
	fi
}

PREVIOUS=$(repo_git rev-parse --short HEAD) || exit 1
if ! repo_git pull --ff-only; then
	echo "Couldn't pull the new version. Nothing was changed" >&2
	exit 1
fi
echo "Version: $PREVIOUS -> $(repo_git rev-parse --short HEAD)"

# the new version of the installer applies the saved settings and restarts the service
if ! "$SCRIPT_DIR/install.sh" --yes; then
	journalctl -u simpledeploy -n 20 --no-pager >&2
	cat >&2 <<END

The update failed. To go back to the previous version, run in $SCRIPT_DIR:
  git checkout $PREVIOUS && sudo ./install.sh --yes
Before the next update, switch back with: git checkout main
END
	exit 1
fi
