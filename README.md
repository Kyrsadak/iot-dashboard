# Arduino IoT Monitoring Dashboard (AI-assisted)

Real-time Flask dashboard for MQTT data from an Arduino UNO R4 WiFi,
developed with a RAG-enabled AI coding agent (Ollama + Aider) and deployed
by a Jenkins pipeline in Docker.

## Files

| File | Purpose | Task |
|---|---|---|
| `mqtt_probe.py` | Listens to the broker, writes `docs/mqtt_payloads.md` | 1 |
| `agent.py` | RAG coding agent: index, retrieve, generate, test, fix, approve, push | 2, 3 |
| `docs/` | Local documentation indexed by the agent | 2 |
| `config.py` | Broker, topics, ports (env variables) | 4 |
| `sensors.py` | Payload parsing + thread-safe `SensorStore` | 4 |
| `mqtt_client.py` | paho-mqtt subscriber with auto-reconnect | 4 |
| `app.py`, `templates/index.html` | Flask app, JSON API, live dashboard | 4 |
| `tests/` | pytest unit tests (no broker / Arduino needed) | 5 |
| `requirements.txt`, `Dockerfile` | Dependencies and container | 6 |
| `Jenkinsfile` | CI/CD pipeline | 7 |
| `run-all.cmd`, `run-all.sh` | The whole assignment with one script (checks first, installs only what is missing) | all |

## Quick start: one script for everything

Windows: double-click `run-all.cmd` (or `.\run-all.cmd` in PowerShell / cmd).
Git Bash or Ubuntu: `bash run-all.sh`. Only check, change nothing: add `--check`.

Everything runs inside WSL (Ubuntu); the project copy lives in `~/iot-dashboard`.
Each step first checks what is already there and installs only what is missing:

0. systemd and `networkingMode=mirrored` in `%USERPROFILE%\.wslconfig`
   (Windows and WSL share `localhost`); asks for `wsl --shutdown` if changed.
1. git, Python, Docker.
2. GitHub login through `gh` (browser code, no passwords); git uses it for push.
3. Clone or update the project, Python environment, push rights
   (offers to create your own repository if you cannot push).
4. Task 5: syntax check, pytest, Flask smoke test.
5. Ollama with both models, aider.
6. Task 1: if the lab broker is reachable, records `docs/mqtt_payloads.md`
   and publishes it.
7. Task 2: builds the RAG index if missing or outdated, shows three queries.
8. Task 7: Jenkins, plugins, the pipeline job; checks the admin password
   (offers a reset), rebuilds a failed build.
9. Tasks 3, 4, 8: starts the AI agent; after its push waits for Jenkins to
   deploy and checks the dashboard.

At the end it prints the status of all eight tasks.

## Step by step

### 0. Setup
```
python -m venv .venv
.venv\Scripts\activate            (Linux: source .venv/bin/activate)
pip install -r requirements.txt -r requirements-agent.txt
ollama pull nomic-embed-text
ollama pull qwen2.5-coder:3b
```

### Task 1 - MQTT investigation (must be in the lab network)
```
python mqtt_probe.py --seconds 60
```
Check `docs/mqtt_payloads.md`, correct the units if needed.
If field names differ from the guesses, update `UNITS` in `sensors.py`.
Then commit the report (the agent requires a clean Git tree) and re-index:
```
git add docs/mqtt_payloads.md
git commit -m "MQTT payload report"
python agent.py --index
```

### Task 2 - RAG knowledge base
```
python agent.py --index
python agent.py --query "How do I reconnect paho mqtt client automatically?"
python agent.py --query "How to test a Flask JSON endpoint with pytest"
python agent.py --query "thread safe shared dictionary with a lock"
```

### Task 3/4 - AI-assisted development
```
python agent.py --test        # all checks must pass first
python agent.py               # enter a development task, e.g.:
```
Example prompts:
* `Show the time since the last MQTT message for every sensor card and mark cards older than 30 seconds as stale.`
* `Add a /api/sensors endpoint that returns the list of supported sensor names.`
* `Display the movement sensor as a large "MOTION / NO MOTION" indicator.`

The 3B model runs on the CPU, so the prompt is kept short: by default Aider
edits only `app.py` and sees just the retrieved documentation and the MQTT
payload report. For dashboard changes: `python agent.py --edit templates/index.html`
(or `--edit app.py,templates/index.html`; slower, the model rewrites both files).

The agent: retrieves docs -> Aider edits the app files -> py_compile,
pytest, Flask smoke test -> on failure sends errors back (max 3 attempts)
-> shows the diff -> asks `y/n` -> commits and pushes -> Jenkins deploys.
If all attempts fail (or you answer `n` and do not keep the changes), the
agent discards the AI edits, so the next run starts from a clean tree.

### Task 5 - Tests
```
python -m pytest -v
```

### Task 6 - GitHub and Docker
Do this once, before the first `python agent.py` run (the agent needs a
commit and a clean tree):
```
git init
git add .
git commit -m "IoT dashboard: initial version"
git branch -M main
git remote add origin https://github.com/<user>/iot-dashboard.git
git push -u origin main

docker build -t iot-dashboard .
docker run -d -p 5000:5000 --name iot-dashboard iot-dashboard
```
Open http://localhost:5000

### Task 7 - Jenkins
New Item -> Pipeline -> "Pipeline script from SCM" -> Git -> repository URL,
branch `*/main`, script path `Jenkinsfile`. The `pollSCM` trigger checks
GitHub every ~2 minutes. The Jenkins agent needs `python3`, `python3-venv`,
`git` and access to Docker.

## Run locally without Docker
```
python app.py            # connects to 192.168.232.253:1883
```
Another broker: set the variable first, then start the app:
```
set MQTT_HOST=127.0.0.1  (PowerShell: $env:MQTT_HOST="127.0.0.1")
python app.py
```
