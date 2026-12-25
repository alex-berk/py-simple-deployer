# Simple Deployer [![Better Stack Badge](https://uptime.betterstack.com/status-badges/v3/monitor/10itm.svg)](https://uptime.betterstack.com/?utm_source=status_badge)

A simple deployer written in plain Python without any external dependencies to manage home projects through GitHub Actions.

## Installation

In order for application to always run in the background it will need to add itself as service.
To start the installation process, run `install.sh` script with `sudo` privileges.

Installer will ask you to provide some variables:
* Your preffered python version. Python 3.11 version (works with 3.10 and newer) might be more stable, but 2.7 might be the version that comes as a default with your distro
* Project direcrory - folder where deployer service will be looking for subdirectories with deploy config file
* Name of the deploy config file. Default is `lhs-deployer-settings.json`, located in the root of each project
* Host and Port to for the deployer to listen
* (optional) URL to clone missing projects from, like `https://github.com/your-name`

The installer saves your answers to `/etc/simpledeploy.env`, which only root can read, and creates a `simpledeploy.service` in the `/etc/systemd/system` directory with content like that:

```
[Unit]
Description=SimpleDeploy Daemon
Wants=network-online.target
After=network-online.target

[Service]
Type=simple
User=root
EnvironmentFile=/etc/simpledeploy.env
ExecStart="<path to your python executable>" "<path to the script>"
Restart=on-failure
KillMode=process
TimeoutStopSec=600

[Install]
WantedBy=multi-user.target
```

After that it will enable the service on boot and start (or restart) it. You should see the message that SimpleDeployer is running, and the deploy token.
You can check it by running `service simpledeploy status` or sending get request to the endpoint (default is `localhost:8069`).

To change the settings, run `install.sh` again. It offers your saved settings as defaults and keeps the token.

## Updating

Run `sudo ./update.sh`. It pulls the new version, applies your saved settings without asking questions, restarts the service and checks that it responds.
If a deploy is running, the restart waits for it to finish, for up to 10 minutes. If the new version doesn't start, the script prints the logs and the commands to go back to the previous one.

## Usage

On each deploy, the deployer checks out the `main` branch of the project and pulls it before running your commands. Send `"pull": false` in the request to skip this and run the commands on the code as it is.

On the server all your projects have to be stored in one directory. Path to that directory should be stored in the `PROJECTS_DIR` that you specified during installation process. If you need to change the direcory, run `install.sh` again.

The service runs as root, and git refuses to work with repositories that belong to another user. Clone the projects as root, or allow each one with `sudo git config --system --add safe.directory <path to the project>`.

### Cloning missing projects

If you set the URL to clone from during the installation, a deploy request for a project without a folder clones the `main` branch of `<URL>/<project>.git` into the projects directory, and then runs its commands. Without the URL such requests get a `404` response.
Anyone with the deploy token can then run the deploy config of any repository under that URL as root, so use a URL where you trust all the repositories.

For private repositories, root needs saved git credentials or an SSH key. With SSH, connect to the host once as root to accept its key. Files that are not in the repository, like `.env`, have to be added by hand: if the first deploy fails without them, add them to the new folder and deploy again.

To turn this off, clear `REPOS_URL` in `/etc/simpledeploy.env` and run `systemctl restart simpledeploy`.

### Adding a deploy config

In the root of your project create a `lhs-deployer-settings.json` file.
It should have an array of `commands`. Each command should have a `name` and `steps` fields. Additionally, it can have an `optional` field.
`name` - string; name of the step for output
`steps` - arrays of strings; commands that should be run in this step. Arguments with spaces can be quoted, but shell features like `&&`, pipes and variables are not supported
`optional` - optional boolean; if `true`, errors on this step can be skipped
Example of valid config file:

```
{
  "commands": [
    {
      "name": "docker cleanup",
      "steps": ["docker stop container-name", "docker rm container-name"],
      "optional": true
    },
    { "name": "build", "steps": ["pipenv run build"] },
    { "name": "start", "steps": ["pipenv run start"] }
  ]
}
```

### Authorization

Deploy requests must include the token that the installer prints at the end, in the `Authorization: Bearer <token>` header. Requests without it get a `401` response.
The token is stored as `UUID` in `/etc/simpledeploy.env` and is kept when you run the installer again. To change it, edit that file and run `systemctl restart simpledeploy`.

### Setting up a Github Action

In Github create a repository secret `DEPLOYER_HOST` with a hostname of your server and `DEPLOYER_TOKEN` with the deploy token. You can do it by going to your repository page on GitHub and going "Settings" -> "Secrets and variables" -> "Actions" -> "Repository secrets".
In the root of your project, create a file `.github/workflows/deploy.yml`
Here's an example of an action that will call deployment service on each merge to `main` branch:

```
name: Deploy

on:
  pull_request:
    types:
      - closed
    branches:
      - main

jobs:
  deploy:
    name: Deploy
    if: github.event.pull_request.merged == true
    runs-on: ubuntu-latest
    steps:
      - name: "Post deploy request"
        run: curl --fail-with-body --silent ${{ secrets.DEPLOYER_HOST }} -X POST -H "Authorization: Bearer ${{ secrets.DEPLOYER_TOKEN }}" --data '{"project":"${{ github.event.repository.name }}"}'

```
