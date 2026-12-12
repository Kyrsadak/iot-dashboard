"""RAG-enabled AI Coding Agent for the Arduino IoT monitoring dashboard.

Usage:
    python agent.py --index              rebuild the RAG knowledge base
    python agent.py --query "text"       show which documentation is retrieved
    python agent.py --install            install application + agent dependencies
    python agent.py --test               run the automated checks only
    python agent.py                      interactive development session
    python agent.py --edit a.py,b.py     same, choosing which files Aider may edit

Workflow: retrieve documentation -> generate code with Aider -> run the
automated checks -> feed errors back for correction (up to MAX_ATTEMPTS)
-> show the diff -> ask the human -> commit and push -> Jenkins deploys.
"""

import json
import os
import shutil
import subprocess
import sys
from pathlib import Path

import numpy as np
import requests
from bs4 import BeautifulSoup


# Configuration: models and RAG

OLLAMA_URL = "http://127.0.0.1:11434"
EMBED_MODEL = "nomic-embed-text"
CODING_MODEL = "ollama_chat/qwen2.5-coder:3b"

DATABASE = Path("knowledge.json")
CONTEXT = Path("rag_context.md")

CHUNK_SIZE = 1200
CHUNK_OVERLAP = 200
TOP_K = 4
MAX_ATTEMPTS = 3

# Documentation grouped by the topics required in Task 2.
DOCUMENTATION = {
    "MQTT communication using Python": [
        "https://eclipse.dev/paho/files/paho.mqtt.python/html/client.html",
        "https://eclipse.dev/paho/files/paho.mqtt.python/html/migrations.html",
    ],
    "Flask web application development": [
        "https://flask.palletsprojects.com/en/stable/quickstart/",
        "https://flask.palletsprojects.com/en/stable/patterns/appfactories/",
        "https://flask.palletsprojects.com/en/stable/templating/",
        "https://flask.palletsprojects.com/en/stable/deploying/gunicorn/",
    ],
    "JSON data processing": [
        "https://docs.python.org/3.12/library/json.html",
        "https://flask.palletsprojects.com/en/stable/api/#flask.json.jsonify",
    ],
    "Concurrent execution and thread safety": [
        "https://docs.python.org/3.12/library/threading.html",
        "https://docs.python.org/3.12/library/collections.html",
    ],
    "Real-time web-based data visualization": [
        "https://developer.mozilla.org/en-US/docs/Web/API/Fetch_API/Using_Fetch",
        "https://developer.mozilla.org/en-US/docs/Web/API/Window/setTimeout",
        "https://developer.mozilla.org/en-US/docs/Web/SVG/Element/polyline",
    ],
    "Automated software testing": [
        "https://flask.palletsprojects.com/en/stable/testing/",
        "https://docs.pytest.org/en/stable/how-to/assert.html",
        "https://docs.pytest.org/en/stable/how-to/fixtures.html",
        "https://docs.pytest.org/en/stable/how-to/parametrize.html",
        "https://docs.python.org/3.12/library/unittest.mock.html",
    ],
    "Python basics": [
        "https://docs.python.org/3.12/tutorial/errors.html",
        "https://docs.python.org/3.12/tutorial/datastructures.html",
    ],
}

# Local project documentation (MQTT payload report from mqtt_probe.py,
# architecture notes). Indexed together with the web pages.
LOCAL_DOCUMENTATION = Path("docs")


# Configuration: application

APP_FILES = [
    "app.py",
    "sensors.py",
    "mqtt_client.py",
    "config.py",
    "templates/index.html",
]

TEST_FILES = [
    "tests/test_sensors.py",
    "tests/test_mqtt_client.py",
    "tests/test_app.py",
]

PYTHON_FILES = [f for f in APP_FILES + TEST_FILES if f.endswith(".py")]

# The 3B model runs on the CPU, so every token of the prompt costs time:
# it reads the whole prompt and rewrites every editable file completely
# ("whole" edit format). By default it edits only app.py; choose other
# files per task:
#     python agent.py --edit templates/index.html
#     python agent.py --edit app.py,templates/index.html
DEFAULT_EDIT_FILES = ["app.py"]

# Extra files shown to the model read-only. Empty by default to keep the
# prompt short: the model gets the retrieved documentation, the MQTT payload
# report and the files it edits; test failures are fed back to it anyway.
# Add files when a task needs them, e.g. ["sensors.py"].
READ_ONLY_FILES = []

REQUIREMENTS = ["requirements.txt", "requirements-agent.txt"]

MQTT_HOST = os.environ.get("MQTT_HOST", "192.168.232.253")
MQTT_PORT = int(os.environ.get("MQTT_PORT", "1883"))
MQTT_TOPICS = [
    "arduino/thermo",
    "arduino/distance",
    "arduino/knob",
    "arduino/movement",
    "arduino/buttons",
]

# Git publication
GIT_REMOTE = "origin"
GIT_BRANCH = "main"
PUBLISH_FILES = APP_FILES + [
    "requirements.txt",
    "Dockerfile",
    "Jenkinsfile",
]


# Configuration: development prompt

PROJECT_PROMPT = f"""
You are working on a Python Flask web dashboard that shows real-time data
from an Arduino UNO R4 WiFi received over MQTT.

Project facts:
- MQTT broker: {MQTT_HOST}:{MQTT_PORT} (TCP, no TLS, no authentication).
- Topics: {", ".join(MQTT_TOPICS)}.
- The real payload formats are described in docs/mqtt_payloads.md if present.
- config.py: all settings, overridable through environment variables.
- sensors.py: parse_payload() and the thread-safe SensorStore
  (every access to shared data is protected by a threading.Lock).
- mqtt_client.py: SensorSubscriber based on paho-mqtt 2.x
  (CallbackAPIVersion.VERSION2, connect_async + loop_start, automatic
  reconnect, subscriptions are made in on_connect, on_message never raises).
- app.py: Flask application factory create_app(); JSON API /api/data,
  /api/status, /api/sensors/<name>, /health; module-level `app` for gunicorn.
- templates/index.html: the dashboard, refreshed with fetch() every second.

Rules:
- Keep the existing public functions, routes and JSON fields working.
- The app must keep running when the broker or the Arduino is offline.
- Malformed payloads and unknown topics must be ignored and counted.
- Tests must never need the real broker or Arduino.
- Do not modify the files in tests/.
""".strip()


os.chdir(Path(__file__).resolve().parent)
os.environ["OLLAMA_API_BASE"] = OLLAMA_URL


# Generate embeddings using Ollama

def embed(texts):
    response = requests.post(
        OLLAMA_URL + "/api/embed",
        json={
            "model": EMBED_MODEL,
            "input": texts
        },
        timeout=300
    )

    response.raise_for_status()

    return response.json()["embeddings"]


# Download and index documentation

def split(text):

    step = CHUNK_SIZE - CHUNK_OVERLAP

    return [
        text[i:i + CHUNK_SIZE]
        for i in range(0, len(text), step)
        if text[i:i + CHUNK_SIZE].strip()
    ]


def download(url):

    response = requests.get(
        url,
        timeout=60,
        headers={"User-Agent": "rag-coding-agent/1.0"}
    )
    response.raise_for_status()

    soup = BeautifulSoup(response.text, "html.parser")

    for tag in soup.select(
        "script, style, nav, header, footer, aside"
    ):
        tag.decompose()

    main = (
        soup.find("main")
        or soup.find(attrs={"role": "main"})
        or soup.body
    )

    if main is None:
        raise requests.RequestException("page has no readable content")

    return main.get_text(" ", strip=True)


def documents():
    """Yield (topic, source, text) for every web page and local file."""

    for topic, urls in DOCUMENTATION.items():

        for url in urls:

            print("Downloading:", url)

            try:
                yield topic, url, download(url)
            except requests.RequestException as error:
                print("  skipped:", error)

    if LOCAL_DOCUMENTATION.exists():

        for path in sorted(LOCAL_DOCUMENTATION.glob("*.md")):

            print("Reading:", path)

            yield (
                "Project documentation",
                str(path).replace("\\", "/"),
                path.read_text(encoding="utf-8")
            )


def build_knowledge():

    records = []

    for topic, source, text in documents():

        chunks = split(text)

        for start in range(0, len(chunks), 16):

            batch = chunks[start:start + 16]

            vectors = embed([
                "search_document: " + topic + ". " + chunk
                for chunk in batch
            ])

            for chunk, vector in zip(batch, vectors):

                records.append({
                    "topic": topic,
                    "source": source,
                    "text": chunk,
                    "embedding": vector
                })

    DATABASE.write_text(
        json.dumps(records),
        encoding="utf-8"
    )

    print("\nIndexed chunks:", len(records))

    for topic in list(DOCUMENTATION) + ["Project documentation"]:

        count = sum(r["topic"] == topic for r in records)
        print(f"  {count:5d}  {topic}")


# Retrieve relevant documentation

def retrieve(task, top_k=TOP_K):

    records = json.loads(
        DATABASE.read_text(encoding="utf-8")
    )

    query = np.array(
        embed(["search_query: " + task])[0]
    )

    vectors = np.array([
        record["embedding"]
        for record in records
    ])

    scores = (vectors @ query) / (
        np.linalg.norm(vectors, axis=1)
        * np.linalg.norm(query)
        + 1e-12
    )

    indexes = np.argsort(scores)[-top_k:][::-1]

    sections = [
        "# Retrieved Technical Documentation"
    ]

    for index in indexes:

        record = records[index]

        print(
            f"Retrieved ({scores[index]:.3f}) "
            f"[{record['topic']}] {record['source']}"
        )

        sections.append(
            "Source: " + record["source"]
            + "\n\n" + record["text"]
        )

    CONTEXT.write_text(
        "\n\n---\n\n".join(sections),
        encoding="utf-8"
    )

    return sections


# Execute a shell command

def run(command):

    result = subprocess.run(
        command,
        capture_output=True,
        text=True,
        errors="replace"
    )

    output = result.stdout + result.stderr

    print(output)

    return result.returncode, output


# Install dependencies

def install_dependencies():

    for requirements in REQUIREMENTS:

        code, _ = run([
            sys.executable, "-m", "pip", "install", "-r", requirements
        ])

        if code != 0:
            return code

    return 0


# Validate generated code (no broker or Arduino needed)

SMOKE_TEST = (
    "from app import app\n"
    "client = app.test_client()\n"
    "assert client.get('/').status_code == 200\n"
    "response = client.get('/api/data')\n"
    "assert response.status_code == 200 and response.is_json\n"
    "data = response.get_json()\n"
    "assert set(data['sensors']) == "
    "{'thermo', 'distance', 'knob', 'movement', 'buttons'}\n"
    "assert client.get('/health').get_json()['status'] == 'ok'\n"
    "print('Smoke test passed')\n"
)


def test_project():

    print("Checking Python syntax...")

    code, output = run([
        sys.executable,
        "-m",
        "py_compile",
        *PYTHON_FILES
    ])

    if code != 0:
        return code, output

    print("Running unit tests...")

    code, output = run([
        sys.executable,
        "-m",
        "pytest",
        "-q"
    ])

    if code != 0:
        return code, output

    print("Running Flask smoke test...")

    return run([
        sys.executable,
        "-c",
        SMOKE_TEST
    ])


# Invoke Aider

def edit_files():

    if "--edit" in sys.argv:

        position = sys.argv.index("--edit")

        if position + 1 >= len(sys.argv):
            sys.exit("Usage: python agent.py --edit app.py,templates/index.html")

        files = sys.argv[position + 1].split(",")

        unknown = [f for f in files if f not in APP_FILES]

        if unknown:
            sys.exit("Not an application file: " + ", ".join(unknown))

        return files

    return DEFAULT_EDIT_FILES


def aider_executable():
    """Prefer the aider installed next to this Python (the .venv), so the
    agent works even when the virtual environment is not activated."""

    scripts = Path(sys.executable).parent

    for name in ("aider.exe", "aider"):

        if (scripts / name).exists():
            return str(scripts / name)

    return shutil.which("aider") or "aider"


AIDER_IGNORE = Path(".aider.agentignore")   # ".aider*" is in .gitignore


def write_aider_ignore(editable, read_only):
    """Hide every other project file from Aider.

    When the model names a file in its answer, Aider (with --yes-always)
    adds that file to the chat and sends everything again: the prompt grew
    from ~3k to ~8k tokens and the model started rewriting files it was
    not asked to touch. Files listed here cannot be added.
    """

    tracked = subprocess.run(["git", "ls-files"], capture_output=True,
                             text=True).stdout
    keep = {f.replace("\\", "/") for f in editable + read_only}
    hidden = [f for f in tracked.splitlines() if f.strip() and f not in keep]

    AIDER_IGNORE.write_text("\n".join("/" + f for f in hidden) + "\n",
                            encoding="utf-8")


def generate_code(task):

    editable = edit_files()

    read_only = [f for f in READ_ONLY_FILES if f not in editable]

    payload_doc = LOCAL_DOCUMENTATION / "mqtt_payloads.md"

    if payload_doc.exists():
        read_only.append(str(payload_doc).replace("\\", "/"))

    write_aider_ignore(editable, read_only)

    command = [
        aider_executable(),
        "--model", CODING_MODEL,
        "--edit-format", "whole",
        "--map-tokens", "0",
        "--chat-language", "English",
        "--aiderignore", str(AIDER_IGNORE),
        "--no-analytics",
        "--no-auto-commits",
        "--no-dirty-commits",
        "--no-show-model-warnings",
        "--yes-always",
        "--read", str(CONTEXT),
    ]

    for path in read_only:
        command += ["--read", path]

    task += (
        "\n\nChange only these files: " + ", ".join(editable) + "."
        + " Return each of them complete, with every existing function and"
        + " route kept. Do not output any other file."
    )

    command += ["--message", task]
    command += editable

    return subprocess.run(command).returncode


# Undo the AI's changes, so the next run starts from a clean Git tree

AI_SESSION_STARTED = False


def restore_project():

    # The agent only starts on a clean tree, so every change and every
    # new (not ignored) file here was made by Aider during this session.
    run(["git", "checkout", "--", "."])
    run(["git", "clean", "-fd"])

    print("The AI changes were discarded; the project is back to the last commit.")


# Publish to GitHub after human approval

def publish(task):

    run(["git", "diff", "--stat", "--", *PUBLISH_FILES])
    run(["git", "diff", "--", *PUBLISH_FILES])

    code, changes = run([
        "git", "status", "--porcelain", "--", *PUBLISH_FILES
    ])

    if code != 0 or not changes.strip():

        print("No changes to publish.")
        return

    answer = input(
        "\nAll checks passed. Commit and push these changes "
        f"to {GIT_REMOTE}/{GIT_BRANCH}? (y/n): "
    )

    if answer.strip().lower() != "y":

        keep = input("Not published. Keep the changes locally? (y/n): ")

        if keep.strip().lower() == "y":
            print("Changes remain local. Commit or discard them "
                  "before the next agent run.")
        else:
            restore_project()

        return

    commands = [
        ["git", "add", "--", *PUBLISH_FILES],
        ["git", "commit", "-m", "RAG agent: " + task[:72]],
        ["git", "push", GIT_REMOTE, "HEAD:" + GIT_BRANCH]
    ]

    for command in commands:

        code, output = run(command)

        if code != 0:

            print("Git operation failed.")
            return

    print("Code pushed successfully.")
    print("Jenkins will detect the repository update and redeploy.")


# Main agent workflow

def main():

    if "--index" in sys.argv:

        build_knowledge()
        return

    if "--query" in sys.argv:

        position = sys.argv.index("--query")
        query = " ".join(sys.argv[position + 1:]) or input("Query: ")

        if not DATABASE.exists():
            build_knowledge()

        sections = retrieve(query)
        print("\n" + "\n\n---\n\n".join(sections)[:3000])
        print(f"\nFull context saved to {CONTEXT}")
        return

    if "--install" in sys.argv:

        sys.exit(install_dependencies())

    if "--test" in sys.argv:

        code, _ = test_project()
        print("All checks passed." if code == 0 else "Checks failed.")
        sys.exit(code)

    code, status = run([
        "git", "status", "--porcelain"
    ])

    if code != 0 or status.strip():

        print("Start with a clean Git working tree.")
        return

    if not DATABASE.exists():

        build_knowledge()

    print("\nChecking existing project...")

    code, output = test_project()

    if code != 0:

        print("Fix existing errors before starting.")
        return

    task = input("\nEnter development task: ")

    if not task.strip():
        return

    print("\nRetrieving documentation...")

    retrieve(task)

    prompt = (
        PROJECT_PROMPT
        + "\n\nTask:\n" + task
        + "\n\nUse the retrieved documentation as reference."
        + "\nPreserve existing functionality."
        + "\nDo not modify the existing tests."
    )

    global AI_SESSION_STARTED
    AI_SESSION_STARTED = True

    for attempt in range(1, MAX_ATTEMPTS + 1):

        print(f"\nAttempt {attempt}/{MAX_ATTEMPTS}")

        code = generate_code(prompt)

        if code != 0:

            print("Aider execution failed.")
            restore_project()
            return

        code, output = test_project()

        if code == 0:

            print("\nAll automated checks passed.")
            break

        prompt = (
            PROJECT_PROMPT
            + "\n\nTask:\n" + task
            + "\n\nThe automated checks failed. "
            + "Correct the following errors:\n"
            + output[-4000:]
            + "\nDo not modify the existing tests."
        )

    else:

        print("Maximum correction attempts reached.")
        print("Changes were not pushed to GitHub.")
        restore_project()
        return

    publish(task)


if __name__ == "__main__":

    try:
        main()
    except KeyboardInterrupt:
        print("\nStopped by the user.")
        if AI_SESSION_STARTED:
            restore_project()
        sys.exit(130)
