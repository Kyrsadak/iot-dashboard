#!/usr/bin/env bash
# =============================================================================
#  One-shot setup of the Arduino IoT dashboard project in WSL (Ubuntu).
#
#  Installs and configures:
#    - git, Python 3 + venv, project dependencies, unit tests
#    - Docker (docker.io)
#    - Ollama + models nomic-embed-text and qwen2.5-coder:3b
#    - aider (via uv, isolated Python 3.12)
#    - Jenkins (official repo, Java 21), plugins, admin user and the
#      "iot-dashboard" pipeline job (Pipeline from SCM -> Jenkinsfile)
#    - clones the GitHub repository and builds the RAG knowledge base
#
#  Usage (inside WSL, as your normal user - NOT root):
#      bash setup-wsl.sh [REPOSITORY_URL]
#
#  Default repository: https://github.com/Kyrsadak/iot-dashboard.git
#  Optional environment variables:
#      PROJECT_DIR=~/iot-dashboard   where to clone the project
#      JENKINS_ADMIN=admin           Jenkins admin user name
#      SKIP_JENKINS=1                do not install Jenkins
#      SKIP_OLLAMA=1                 do not install Ollama / models
#      SKIP_INDEX=1                  do not build the RAG knowledge base
#
#  The script is safe to run again: finished steps are skipped.
# =============================================================================

set -euo pipefail

REPO_URL="${1:-${REPO_URL:-https://github.com/Kyrsadak/iot-dashboard.git}}"
PROJECT_DIR="${PROJECT_DIR:-$HOME/iot-dashboard}"
JENKINS_ADMIN="${JENKINS_ADMIN:-admin}"
JENKINS_URL="http://localhost:8080"
JENKINS_HOME="/var/lib/jenkins"
JENKINS_JOB="iot-dashboard"
JENKINS_PLUGINS="workflow-aggregator git junit timestamper pipeline-graph-view"
OLLAMA_MODELS="nomic-embed-text qwen2.5-coder:3b"
LOG="$HOME/iot-setup.log"

# --- output helpers -----------------------------------------------------------

if [ -t 1 ]; then
    BOLD=$'\e[1m'; GREEN=$'\e[32m'; YELLOW=$'\e[33m'; RED=$'\e[31m'; RESET=$'\e[0m'
else
    BOLD=""; GREEN=""; YELLOW=""; RED=""; RESET=""
fi

step() { printf '\n%s==> %s%s\n' "$BOLD" "$*" "$RESET"; }
ok()   { printf '%s  OK%s  %s\n' "$GREEN" "$RESET" "$*"; }
warn() { printf '%s  !!%s  %s\n' "$YELLOW" "$RESET" "$*"; }
die()  { printf '%sERROR:%s %s\n' "$RED" "$RESET" "$*" >&2; exit 1; }

wait_for() {
    # wait_for <seconds> <description> <command...>
    local seconds="$1" what="$2"; shift 2
    local i
    for ((i = 0; i < seconds; i += 3)); do
        if "$@" >/dev/null 2>&1; then return 0; fi
        sleep 3
    done
    warn "Timed out waiting for $what"
    return 1
}

# --- 0. preconditions -----------------------------------------------------------

[ "$(id -u)" -ne 0 ] || die "Run this script as your normal user (without sudo)."
grep -qi microsoft /proc/version 2>/dev/null || warn "This does not look like WSL; continuing anyway."
command -v apt-get >/dev/null || die "This script supports Ubuntu/Debian (apt) only."

exec > >(tee -a "$LOG") 2>&1
echo "Log file: $LOG"

step "Checking sudo access"
sudo -v || die "sudo is required."
# Keep sudo alive while long downloads run.
( while kill -0 "$$" 2>/dev/null; do sudo -n true; sleep 50; done ) 2>/dev/null &
ok "sudo"

step "Checking systemd (needed for Docker, Ollama and Jenkins services)"
if [ "$(ps -p 1 -o comm=)" != "systemd" ]; then
    if grep -q '^\[boot\]' /etc/wsl.conf 2>/dev/null; then
        grep -q '^systemd=true' /etc/wsl.conf \
            || sudo sed -i '/^\[boot\]/a systemd=true' /etc/wsl.conf
    else
        printf '\n[boot]\nsystemd=true\n' | sudo tee -a /etc/wsl.conf >/dev/null
    fi
    warn "systemd has been enabled in /etc/wsl.conf, but WSL must be restarted."
    echo
    echo "  1. In Windows PowerShell run:   wsl --shutdown"
    echo "  2. Open Ubuntu again and re-run: bash $(realpath "$0") $REPO_URL"
    exit 0
fi
ok "systemd is running"

# --- 1. system packages -----------------------------------------------------------

step "Installing system packages"
sudo apt-get update -y
sudo DEBIAN_FRONTEND=noninteractive apt-get install -y \
    git curl ca-certificates gnupg zstd \
    python3 python3-venv python3-pip \
    docker.io
# BuildKit builder; not packaged on every Ubuntu release.
sudo DEBIAN_FRONTEND=noninteractive apt-get install -y docker-buildx \
    || warn "docker-buildx not available; Docker will use the legacy builder"
ok "base packages"

step "Configuring Docker"
sudo systemctl enable --now docker
sudo usermod -aG docker "$USER"
ok "Docker $(sudo docker version --format '{{.Server.Version}}' 2>/dev/null || echo '?')"

# --- 2. git and GitHub access ---------------------------------------------------------

step "Configuring git"
GCM="/mnt/c/Program Files/Git/mingw64/bin/git-credential-manager.exe"
if [ -z "$(git config --global credential.helper || true)" ] && [ -x "$GCM" ]; then
    # Reuse the GitHub login already stored in Windows (Git for Windows).
    # git runs the helper through the shell: escape the space in "Program Files".
    git config --global credential.helper "${GCM// /\\ }"
    ok "using Windows Git Credential Manager for GitHub"
fi
if [ -z "$(git config --global user.name || true)" ]; then
    read -r -p "  Your name for git commits: " git_name
    git config --global user.name "$git_name"
fi
if [ -z "$(git config --global user.email || true)" ]; then
    read -r -p "  Your e-mail for git commits (as on GitHub): " git_email
    git config --global user.email "$git_email"
fi
git config --global init.defaultBranch main
ok "git as $(git config --global user.name) <$(git config --global user.email)>"

step "Getting the project from $REPO_URL"
if [ -d "$PROJECT_DIR/.git" ]; then
    git -C "$PROJECT_DIR" pull --ff-only || warn "Could not update $PROJECT_DIR (local changes?)"
else
    git clone "$REPO_URL" "$PROJECT_DIR"
fi
ok "project in $PROJECT_DIR"

# --- 3. Python environment and tests ----------------------------------------------------

step "Creating the Python environment"
cd "$PROJECT_DIR"
[ -x .venv/bin/python ] || python3 -m venv .venv
.venv/bin/python -m pip install --quiet --upgrade pip
.venv/bin/python -m pip install --quiet -r requirements.txt numpy requests beautifulsoup4
ok "$(.venv/bin/python --version) in $PROJECT_DIR/.venv"

step "Running the unit tests"
if .venv/bin/python -m pytest -q; then
    ok "tests passed"
else
    warn "some tests failed - see the output above"
fi

# --- 4. aider ---------------------------------------------------------------------------

step "Installing aider"
export PATH="$HOME/.local/bin:$PATH"
if ! command -v uv >/dev/null; then
    curl -LsSf https://astral.sh/uv/install.sh | sh
fi
# aider needs Python <= 3.12; uv downloads its own 3.12 for it.
if ! command -v aider >/dev/null; then
    uv tool install --python 3.12 aider-chat
fi
uv tool update-shell >/dev/null 2>&1 || true
ok "$(aider --version 2>/dev/null || echo 'aider installed')"

# --- 5. Ollama and models -----------------------------------------------------------------

if [ "${SKIP_OLLAMA:-0}" != "1" ]; then
    step "Installing Ollama"
    if ! command -v ollama >/dev/null; then
        curl -fsSL https://ollama.com/install.sh | sh
    fi
    sudo systemctl enable --now ollama >/dev/null 2>&1 || true
    wait_for 60 "Ollama API" curl -sf http://127.0.0.1:11434/api/version \
        || die "Ollama is not responding on 127.0.0.1:11434"
    ok "Ollama $(ollama --version 2>/dev/null | awk '{print $NF}')"

    step "Downloading models (about 2.2 GB, may take a while)"
    for model in $OLLAMA_MODELS; do
        if ollama list | awk '{print $1}' | grep -qx "$model\(:latest\)\?"; then
            ok "$model already present"
        else
            ollama pull "$model"
            ok "$model"
        fi
    done
fi

# --- 6. Jenkins -------------------------------------------------------------------------------

if [ "${SKIP_JENKINS:-0}" != "1" ]; then
    step "Installing Jenkins"
    if ! dpkg -s jenkins >/dev/null 2>&1; then
        sudo DEBIAN_FRONTEND=noninteractive apt-get install -y fontconfig openjdk-21-jre-headless
        sudo install -d -m 0755 /etc/apt/keyrings
        sudo curl -fsSL -o /etc/apt/keyrings/jenkins-keyring.asc \
            https://pkg.jenkins.io/debian-stable/jenkins.io-2026.key
        echo "deb [signed-by=/etc/apt/keyrings/jenkins-keyring.asc] https://pkg.jenkins.io/debian-stable binary/" \
            | sudo tee /etc/apt/sources.list.d/jenkins.list >/dev/null
        sudo apt-get update -y
        sudo DEBIAN_FRONTEND=noninteractive apt-get install -y jenkins
    fi
    # The pipeline builds and runs Docker containers.
    sudo usermod -aG docker jenkins
    ok "Jenkins package"

    # A Jenkins whose setup wizard was never finished is configured by us;
    # an already configured Jenkins keeps its users and security settings.
    CONFIGURE_SECURITY=false
    if ! sudo test -f "$JENKINS_HOME/jenkins.install.InstallUtil.lastExecVersion"; then
        CONFIGURE_SECURITY=true
    fi

    JENKINS_PASSWORD=""
    if [ "$CONFIGURE_SECURITY" = true ]; then
        echo
        echo "  Choose a password for the Jenkins user '$JENKINS_ADMIN'"
        while true; do
            read -r -s -p "  Password: " p1; echo
            read -r -s -p "  Repeat:   " p2; echo
            if [ -n "$p1" ] && [ "$p1" = "$p2" ]; then JENKINS_PASSWORD="$p1"; break; fi
            warn "Passwords are empty or do not match, try again."
        done
    fi

    step "Installing Jenkins plugins"
    sudo systemctl stop jenkins || true
    JPM_URL=$(curl -fsSL https://api.github.com/repos/jenkinsci/plugin-installation-manager-tool/releases/latest \
        | grep -o '"browser_download_url": *"[^"]*\.jar"' | head -1 | cut -d'"' -f4)
    [ -n "$JPM_URL" ] || die "Could not find the Jenkins plugin manager download."
    JPM_JAR=$(mktemp --suffix=.jar)
    curl -fsSL -o "$JPM_JAR" "$JPM_URL"
    chmod 644 "$JPM_JAR"
    sudo -u jenkins java -jar "$JPM_JAR" \
        --war /usr/share/java/jenkins.war \
        --plugin-download-directory "$JENKINS_HOME/plugins" \
        --plugins $JENKINS_PLUGINS
    rm -f "$JPM_JAR"
    ok "plugins: $JENKINS_PLUGINS"

    step "Configuring Jenkins"
    # Skip the interactive setup wizard.
    sudo install -d /etc/systemd/system/jenkins.service.d
    printf '[Service]\nEnvironment="JAVA_OPTS=-Djava.awt.headless=true -Djenkins.install.runSetupWizard=false"\n' \
        | sudo tee /etc/systemd/system/jenkins.service.d/override.conf >/dev/null

    # One-time init script: admin user (fresh Jenkins only) + pipeline job.
    sudo install -d -o jenkins -g jenkins "$JENKINS_HOME/init.groovy.d"
    {
        printf 'configureSecurity=%s\n' "$CONFIGURE_SECURITY"
        printf 'adminUser=%s\n' "$JENKINS_ADMIN"
        printf 'adminPassword=%s\n' "$JENKINS_PASSWORD"
        printf 'repoUrl=%s\n' "$REPO_URL"
        printf 'jobName=%s\n' "$JENKINS_JOB"
    } | sudo install -m 600 -o jenkins -g jenkins /dev/stdin "$JENKINS_HOME/init.groovy.d/iot-setup.properties"
    unset JENKINS_PASSWORD p1 p2

    sudo install -m 644 -o jenkins -g jenkins /dev/stdin "$JENKINS_HOME/init.groovy.d/iot-setup.groovy" <<'GROOVY'
import hudson.plugins.git.BranchSpec
import hudson.plugins.git.GitSCM
import hudson.security.FullControlOnceLoggedInAuthorizationStrategy
import hudson.security.HudsonPrivateSecurityRealm
import jenkins.install.InstallUtil
import jenkins.model.Jenkins
import org.jenkinsci.plugins.workflow.cps.CpsScmFlowDefinition
import org.jenkinsci.plugins.workflow.job.WorkflowJob

def jenkins = Jenkins.get()
def dir = new File(jenkins.rootDir, "init.groovy.d")
def propsFile = new File(dir, "iot-setup.properties")
if (!propsFile.exists()) {
    return
}
def props = new Properties()
propsFile.withInputStream { props.load(it) }

try {
    if (props.configureSecurity == "true") {
        def realm = jenkins.securityRealm instanceof HudsonPrivateSecurityRealm \
            ? jenkins.securityRealm : new HudsonPrivateSecurityRealm(false)
        // Creates the user, or sets the password of an existing one
        // (e.g. the "admin" made by the unfinished setup wizard).
        realm.createAccount(props.adminUser, props.adminPassword)
        jenkins.securityRealm = realm
        def strategy = new FullControlOnceLoggedInAuthorizationStrategy()
        strategy.allowAnonymousRead = false
        jenkins.authorizationStrategy = strategy
        InstallUtil.saveLastExecVersion()
        println "[iot-setup] admin user '${props.adminUser}' configured"
    }

    def job = jenkins.getItem(props.jobName)
    if (job == null) {
        job = jenkins.createProject(WorkflowJob, props.jobName)
        def scm = new GitSCM(
            GitSCM.createRepoList(props.repoUrl, null),
            [new BranchSpec("*/main")],
            null, null, [])
        job.definition = new CpsScmFlowDefinition(scm, "Jenkinsfile")
        job.save()
        // The first build registers the pollSCM trigger from the Jenkinsfile.
        job.scheduleBuild2(5)
        println "[iot-setup] job '${props.jobName}' created for ${props.repoUrl}"
    }
    jenkins.save()
} finally {
    // Never leave the password on disk.
    propsFile.delete()
    new File(dir, "iot-setup.groovy").delete()
}
GROOVY

    sudo systemctl daemon-reload
    sudo systemctl enable jenkins >/dev/null 2>&1 || true
    sudo systemctl restart jenkins
    wait_for 300 "Jenkins" bash -c "curl -s -o /dev/null -w '%{http_code}' $JENKINS_URL/login | grep -qE '200|403'" \
        || die "Jenkins did not start; see: sudo journalctl -u jenkins"
    if wait_for 120 "the Jenkins job" sudo test -f "$JENKINS_HOME/jobs/$JENKINS_JOB/config.xml"; then
        ok "Jenkins job '$JENKINS_JOB' exists, first build scheduled"
    else
        warn "Job was not created; check: sudo journalctl -u jenkins | grep iot-setup"
    fi
    sudo rm -f "$JENKINS_HOME/init.groovy.d/iot-setup.properties" "$JENKINS_HOME/init.groovy.d/iot-setup.groovy"
fi

# --- 7. RAG knowledge base -----------------------------------------------------------------

if [ "${SKIP_INDEX:-0}" != "1" ] && [ "${SKIP_OLLAMA:-0}" != "1" ]; then
    step "Building the RAG knowledge base (a few minutes)"
    cd "$PROJECT_DIR"
    if .venv/bin/python agent.py --index; then
        ok "knowledge.json built"
    else
        warn "Indexing failed; run later: .venv/bin/python agent.py --index"
    fi
fi

# --- done ----------------------------------------------------------------------------------------

step "Done"
cat <<EOF

  Project:        $PROJECT_DIR
  Jenkins:        $JENKINS_URL   (user: $JENKINS_ADMIN)
  Dashboard:      http://localhost:5000   (after the first Jenkins build)
  Log:            $LOG

  Next steps:
    1. Close and reopen the Ubuntu terminal (docker group and PATH changes).
    2. cd $PROJECT_DIR && source .venv/bin/activate
    3. python agent.py --query "How do I reconnect a paho mqtt client?"
    4. python agent.py          # AI development session -> push -> Jenkins

  Pushing from the agent needs write access to:
    $REPO_URL
  (use your own fork/repository or ask the owner to add you as a collaborator)

EOF
