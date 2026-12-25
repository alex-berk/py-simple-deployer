import hmac
import shlex
import signal
import subprocess
import sys
import threading
import os
import json
import re
from dataclasses import dataclass
from http.server import ThreadingHTTPServer, BaseHTTPRequestHandler
from typing import Optional, Tuple


PROJECTS_DIR = os.getenv("PROJECTS_DIR")
SETTINGS_FILENAME = os.getenv(
    "SETTINGS_FILENAME", "lhs-deployer-settings.json")
HOST = os.getenv("HOST", "0.0.0.0")
PORT = os.getenv("PORT", "8069")
UUID = os.getenv("UUID")
REPOS_URL = os.getenv("REPOS_URL", "")

if not PROJECTS_DIR:
    raise Exception(f"Missing env param PROJECTS_DIR")

if not UUID:
    raise Exception("Missing env param UUID")

# requests are handled in parallel, but only one deploy can run at a time
DEPLOY_LOCK = threading.Lock()


@dataclass
class Command:
    name: str
    steps: list[str]
    optional: bool


@dataclass
class ErrorDetails:
    code: int
    stderr: str
    command: str
    step: str


@dataclass
class CommandResult:
    error: bool
    details: ErrorDetails | None = None


class Deployer:
    def __init__(self, base_path: str) -> None:
        self.base_path = base_path
        self._settings = {}
        self._commands: list[Command] = []
        self._parse_settings()

    def _parse_settings(self) -> None:
        settings_path = os.path.join(self.base_path, SETTINGS_FILENAME)
        with open(settings_path) as f:
            self._settings = json.load(f)
        parsed_commands = self._settings.get("commands", [])
        for command in parsed_commands:
            self._commands.append(
                Command(command["name"], command["steps"], command.get("optional", False)))

    def _run_command(self, command: Command) -> CommandResult:
        for step in command.steps:
            try:
                command_out = subprocess.run(
                    shlex.split(step), capture_output=True, text=True, cwd=self.base_path)
                code, stderr = command_out.returncode, command_out.stderr
            except (IndexError, OSError, ValueError) as e:  # missing executable or malformed step
                code, stderr = 127, str(e)
            if code and not command.optional:  # check for non-zero return code
                return CommandResult(True, ErrorDetails(code=code, stderr=stderr,
                                                        command=command.name, step=step))
        return CommandResult(error=False)

    def deploy(self, pull_first: bool) -> CommandResult:
        commands_to_run = self._commands
        if pull_first:
            commands_to_run.insert(0, Command(
                "Pull new code", ["git checkout main", "git pull"], False))

        result = CommandResult(error=False)
        for command in commands_to_run:
            result = self._run_command(command)
            if result.error:
                break
        return result


class DeployerOrchestrator:
    def __init__(self, base_dir: str) -> None:
        self.base_dir = base_dir
        self._deployers = {}
        self._invalid_settings = {}
        self._find_project_settings()

    def _find_project_settings(self):
        try:
            _, project_dirs, _ = next(os.walk(self.base_dir))
        except StopIteration:
            return ("Couldn't find the folder with projects:",
                    self.base_dir)
        for project_dir in project_dirs:
            self._load_project(project_dir)

    def _load_project(self, project_dir):
        path = os.path.join(self.base_dir, project_dir)
        if os.path.exists(os.path.join(path, SETTINGS_FILENAME)):
            # one broken config shouldn't affect other projects
            try:
                self._deployers[project_dir] = Deployer(path)
            except (AttributeError, EnvironmentError, KeyError, TypeError, ValueError) as e:
                self._invalid_settings[project_dir] = repr(e)

    def _clone_project(self, project_name: str, path: str) -> Optional[str]:
        """Returns an error text if the project couldn't be cloned"""
        try:
            command_out = subprocess.run(
                ["git", "clone", "--branch", "main", "--", REPOS_URL.rstrip("/") + "/" + project_name + ".git", path],
                capture_output=True, text=True)
        except OSError as e:
            return str(e)
        return command_out.stderr if command_out.returncode else None

    def run_deployer(self, project_name: str, pull_first: bool) -> Tuple[dict, Optional[int]]:
        with DEPLOY_LOCK:
            return self._run_deployer(project_name, pull_first)

    def _run_deployer(self, project_name: str, pull_first: bool) -> Tuple[dict, Optional[int]]:
        path = os.path.join(self.base_dir, project_name)
        # the name becomes a part of the path and the url, so it can't have slashes
        is_valid_name = re.match(r"^(?!\.+$)[A-Za-z0-9._-]+\Z", project_name)
        if is_valid_name and project_name not in self._deployers and project_name not in self._invalid_settings:
            if REPOS_URL and not os.path.exists(path):
                error = self._clone_project(project_name, path)
                if error:
                    return ({"message": "Couldn't clone project '{}': {}".format(project_name, error)}, 500)
                pull_first = False
            # another request could have cloned it while this one was waiting
            self._load_project(project_name)

        if project_name in self._invalid_settings:
            return ({"message": "Invalid deploy settings for project '{}': {}".format(
                project_name, self._invalid_settings[project_name])}, 500)
        deployer = self._deployers.get(project_name)
        if not deployer and is_valid_name and os.path.isdir(path):
            return ({"message": "project '{}' doesn't have {}".format(project_name, SETTINGS_FILENAME)}, 404)
        if not deployer:
            return ({"message": f"project '{project_name}' doesn't exist"}, 404)
        result = deployer.deploy(pull_first)
        if result.error:
            return ({"message": f"Encountered an error while running. Details:\nCommand: {result.details.command}, Step: '{result.details.step}'\n{result.details.code}: {result.details.stderr}"}, 500)

        return ({"message": "Success"},)


class Server(BaseHTTPRequestHandler):
    timeout = 30  # seconds to wait for data from a client

    def __init__(self, *args, **kwargs):
        self.orchestrator = DeployerOrchestrator(PROJECTS_DIR)
        super().__init__(*args, **kwargs)

    def respond_text(self, content, response_code=200, content_type="text/html"):
        self.send_response(response_code)
        self.send_header("Content-type", content_type)
        self.end_headers()
        self.wfile.write(bytes(content + "\n", "utf-8"))

    def respond_json(self, data, response_code=200):
        self.respond_text(json.dumps(data), response_code,
                          content_type="application-json")

    def is_authorized(self):
        token = self.headers.get("Authorization", "")
        expected = "Bearer " + UUID
        return hmac.compare_digest(token.encode(), expected.encode())

    def do_POST(self):
        if not self.is_authorized():
            self.respond_json({"message": "Unauthorized"}, 401)
            return

        try:
            content_len = int(self.headers.get('Content-Length'))
            post_body = json.loads(
                self.rfile.read(content_len).decode('utf-8'))
        except (TypeError, ValueError):
            post_body = {}

        if not isinstance(post_body, dict):
            post_body = {}

        project = post_body.get("project")
        pull = bool(post_body.get("pull", True))
        if not project or not isinstance(project, str):
            self.respond_json({"message": "Need to specify the project"}, 400)
            return

        self.respond_json(
            *self.orchestrator.run_deployer(project, pull))

    def do_GET(self):
        self.respond_json({"health": "ok"})


server = ThreadingHTTPServer((HOST, int(PORT)), Server)
server.daemon_threads = False
# on SIGTERM stop accepting requests, but finish the ones that are already running
signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
try:
    server.serve_forever()
finally:
    server.server_close()
