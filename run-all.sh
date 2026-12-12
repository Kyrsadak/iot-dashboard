#!/usr/bin/env bash
# Started by "sh" or another shell? Restart with bash (POSIX-compatible line).
if [ -z "${BASH_VERSION:-}" ]; then exec bash "$0" "$@"; fi
# =============================================================================
#  Arduino IoT dashboard: the whole assignment (Tasks 1-8) with one script.
#
#  Works from any shell:
#      Windows:  double-click run-all.cmd, or in PowerShell / cmd:  .\run-all.cmd
#      Git Bash: bash run-all.sh          (restarts itself inside WSL)
#      Ubuntu:   bash run-all.sh
#
#      bash run-all.sh --check    only check and report, change nothing
#
#  Everything runs inside WSL (Ubuntu): Docker, Jenkins, Ollama, aider and
#  the project copy in ~/iot-dashboard. Each step first checks what is
#  already there and installs or changes only what is missing.
# =============================================================================

# --- run inside WSL, whatever shell started us -------------------------------

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
case "$(uname -s)" in
    MINGW*|MSYS*|CYGWIN*)
        # Git Bash on Windows: run this same script in WSL.
        cd "$SCRIPT_DIR" || exit 1
        exec env MSYS_NO_PATHCONV=1 wsl.exe --cd "$(pwd -W)" -- bash ./run-all.sh "$@"
        ;;
esac

set -u -o pipefail

CHECK_ONLY=false
[ "${1:-}" = "--check" ] && CHECK_ONLY=true

DEFAULT_REPO="https://github.com/Kyrsadak/iot-dashboard.git"
PROJECT_DIR="${PROJECT_DIR:-$HOME/iot-dashboard}"
MQTT_HOST="${MQTT_HOST:-192.168.232.253}"
MQTT_PORT="${MQTT_PORT:-1883}"
OLLAMA_MODELS="nomic-embed-text qwen2.5-coder:3b"
JENKINS_URL="http://localhost:8080"
JENKINS_HOME="/var/lib/jenkins"
JENKINS_JOB="iot-dashboard"
JENKINS_USER="admin"
JENKINS_PLUGINS="workflow-aggregator git junit timestamper pipeline-graph-view"
JOB_DIR="$JENKINS_HOME/jobs/$JENKINS_JOB"
APP_URL="http://localhost:5000"

export PATH="$HOME/.local/bin:$PATH"

# --- output helpers -----------------------------------------------------------

if [ -t 1 ]; then
    B=$'\e[1m'; G=$'\e[32m'; Y=$'\e[33m'; R=$'\e[31m'; N=$'\e[0m'
else
    B=""; G=""; Y=""; R=""; N=""
fi
step() { printf '\n%s==> %s%s\n' "$B" "$*" "$N"; }
ok()   { printf '  %sOK%s   %s\n' "$G" "$N" "$*"; }
warn() { printf '  %s!!%s   %s\n' "$Y" "$N" "$*"; }
info() { printf '       %s\n' "$*"; }
die()  { printf '\n%sОШИБКА:%s %s\n' "$R" "$N" "$*" >&2; exit 1; }

# Without a terminal (started by another program) nobody can answer:
# every question is skipped and answered "no".
INTERACTIVE=true
( : </dev/tty ) 2>/dev/null || INTERACTIVE=false

# ask "question" default(y|n) -> returns 0 for yes
ask() {
    if ! $INTERACTIVE; then
        info "(нет терминала — пропускаю вопрос: $1)"
        return 1
    fi
    local answer hint="[y/N]"
    [ "$2" = y ] && hint="[Y/n]"
    read -r -p "  ?    $1 $hint " answer </dev/tty || answer=""
    answer="${answer:-$2}"
    [[ "$answer" =~ ^[YyДд] ]]
}

wait_for() {  # wait_for <seconds> <command...>
    local seconds="$1"; shift
    local i
    for ((i = 0; i < seconds; i += 3)); do
        "$@" >/dev/null 2>&1 && return 0
        sleep 3
    done
    return 1
}

have() { command -v "$1" >/dev/null 2>&1; }
pkg_installed() { dpkg -s "$1" >/dev/null 2>&1; }

# Task status for the final report.
declare -A STATUS
mark() { STATUS[$1]="$2"; }

need_sudo() {
    $CHECK_ONLY && return 1
    if [ -z "${SUDO_READY:-}" ]; then
        info "Нужен пароль Ubuntu (sudo) для установки/настройки:"
        sudo -v || die "без sudo продолжить нельзя."
        ( while kill -0 "$$" 2>/dev/null; do sudo -n true; sleep 50; done ) 2>/dev/null &
        SUDO_READY=1
    fi
}

# =============================================================================
step "0. Проверка среды"
# =============================================================================

[ "$(id -u)" -ne 0 ] || die "Запускайте от обычного пользователя, без sudo."
grep -qi microsoft /proc/version 2>/dev/null || warn "Похоже, это не WSL — продолжаю."
have apt-get || die "Нужна Ubuntu/Debian (apt)."
$CHECK_ONLY && info "Режим --check: только проверка, ничего не меняется."

# systemd is needed for the Docker, Jenkins and Ollama services.
if [ "$(ps -p 1 -o comm=)" = "systemd" ]; then
    ok "systemd работает"
else
    $CHECK_ONLY && die "systemd выключен в WSL — запустите скрипт без --check."
    need_sudo
    if grep -q '^\[boot\]' /etc/wsl.conf 2>/dev/null; then
        grep -q '^systemd=true' /etc/wsl.conf || sudo sed -i '/^\[boot\]/a systemd=true' /etc/wsl.conf
    else
        printf '\n[boot]\nsystemd=true\n' | sudo tee -a /etc/wsl.conf >/dev/null
    fi
    warn "systemd включён, нужен перезапуск WSL:"
    info "1) в PowerShell:  wsl --shutdown"
    info "2) запустите этот скрипт ещё раз"
    exit 0
fi

# Mirrored networking: Windows and WSL share "localhost" (browser -> Jenkins,
# dashboard, Ollama) and the lab network. Without it localhost broke once.
WIN_PROFILE=""
if have cmd.exe; then
    WIN_PROFILE="$(cmd.exe /c 'echo %USERPROFILE%' 2>/dev/null | tr -d '\r')"
fi
if [ -n "$WIN_PROFILE" ] && have wslpath; then
    WSLCONFIG="$(wslpath "$WIN_PROFILE")/.wslconfig"
    if grep -qs '^networkingMode=mirrored' "$WSLCONFIG"; then
        ok "сеть WSL: mirrored (localhost общий с Windows)"
    elif $CHECK_ONLY; then
        warn "в $WIN_PROFILE\\.wslconfig нет networkingMode=mirrored"
    else
        if grep -qs '^\[wsl2\]' "$WSLCONFIG"; then
            sed -i '/^\[wsl2\]/a networkingMode=mirrored' "$WSLCONFIG"
        else
            printf '[wsl2]\nnetworkingMode=mirrored\n' >> "$WSLCONFIG"
        fi
        warn "включил networkingMode=mirrored в $WIN_PROFILE\\.wslconfig"
        info "1) в PowerShell:  wsl --shutdown"
        info "2) запустите этот скрипт ещё раз"
        exit 0
    fi
fi

# WSL stops Ubuntu a few seconds after the last window closes, and Jenkins,
# Docker and the dashboard stop with it. A hidden background process keeps
# Ubuntu running until Windows restarts (run this script again after that).
KEEPALIVE="$HOME/.iot-keepalive.sh"
if pgrep -f "$KEEPALIVE" >/dev/null; then
    ok "Ubuntu не заснёт после закрытия окна (фоновый процесс уже запущен)"
elif $CHECK_ONLY; then
    warn "Ubuntu выключится после закрытия окна — Jenkins и дашборд станут недоступны"
elif have powershell.exe; then
    printf '#!/bin/sh\n# Keeps WSL running for Jenkins and the dashboard.\nwhile :; do sleep 3600; done\n' > "$KEEPALIVE"
    chmod +x "$KEEPALIVE"
    powershell.exe -NoProfile -Command "Start-Process -WindowStyle Hidden -FilePath wsl.exe -ArgumentList '-d','${WSL_DISTRO_NAME:-Ubuntu}','--exec','$KEEPALIVE'" >/dev/null 2>&1
    if wait_for 15 pgrep -f "$KEEPALIVE"; then
        ok "Ubuntu теперь не заснёт после закрытия окна (до перезагрузки Windows)"
    else
        warn "не удалось запустить фоновый процесс — не закрывайте окно Ubuntu во время работы"
    fi
fi

# =============================================================================
step "1. Системные пакеты и Docker"
# =============================================================================

missing=()
for p in git curl ca-certificates python3 python3-venv python3-pip docker.io zstd; do
    pkg_installed "$p" || missing+=("$p")
done
if [ ${#missing[@]} -eq 0 ]; then
    ok "все пакеты уже установлены"
elif $CHECK_ONLY; then
    warn "не хватает пакетов: ${missing[*]}"
else
    need_sudo
    sudo apt-get update -y
    sudo DEBIAN_FRONTEND=noninteractive apt-get install -y "${missing[@]}" || die "apt-get install"
    pkg_installed docker-buildx || sudo DEBIAN_FRONTEND=noninteractive apt-get install -y docker-buildx || true
    ok "установлено: ${missing[*]}"
fi

if systemctl is-active --quiet docker; then
    ok "Docker работает"
elif ! $CHECK_ONLY; then
    need_sudo; sudo systemctl enable --now docker && ok "Docker запущен"
else
    warn "Docker не запущен"
fi
if ! id -nG | grep -qw docker; then
    if ! $CHECK_ONLY; then need_sudo; sudo usermod -aG docker "$USER"; fi
    warn "пользователь добавлен в группу docker (вступит в силу после перезапуска терминала)"
fi

# =============================================================================
step "2. GitHub"
# =============================================================================

if ! have gh; then
    if $CHECK_ONLY; then
        warn "GitHub CLI (gh) не установлен"
    else
        need_sudo
        sudo DEBIAN_FRONTEND=noninteractive apt-get install -y gh || die "не удалось установить gh"
    fi
fi

GH_LOGIN=""
if have gh && gh auth status -h github.com >/dev/null 2>&1; then
    GH_LOGIN="$(gh api user --jq .login 2>/dev/null)"
    ok "GitHub подключён: $GH_LOGIN"
elif $CHECK_ONLY; then
    warn "GitHub не подключён"
else
    echo
    info "Нужно подключить GitHub. Сейчас появится код из 8 символов и ссылка."
    info "Откройте https://github.com/login/device в браузере Windows,"
    info "войдите в свой аккаунт и введите этот код."
    echo
    gh auth login -h github.com -p https -w || die "вход в GitHub не выполнен"
    GH_LOGIN="$(gh api user --jq .login)"
    ok "GitHub подключён: $GH_LOGIN"
fi

if [ -n "$GH_LOGIN" ] && ! $CHECK_ONLY; then
    # git push/pull use the gh login (no passwords, works in WSL).
    gh auth setup-git -h github.com
    if [ -z "$(git config --global user.name || true)" ]; then
        git config --global user.name "$(gh api user --jq '.name // .login')"
    fi
    if [ -z "$(git config --global user.email || true)" ]; then
        git config --global user.email "$(gh api user --jq '"\(.id)+\(.login)@users.noreply.github.com"')"
    fi
    git config --global init.defaultBranch main
fi
[ -n "$(git config --global user.name || true)" ] \
    && ok "git: $(git config --global user.name) <$(git config --global user.email)>"

# =============================================================================
step "3. Проект ($PROJECT_DIR)"
# =============================================================================

if [ -d "$PROJECT_DIR/.git" ]; then
    REPO_URL="$(git -C "$PROJECT_DIR" remote get-url origin)"
    ok "проект уже скачан, репозиторий $REPO_URL"
    if ! $CHECK_ONLY; then
        if [ -z "$(git -C "$PROJECT_DIR" status --porcelain)" ]; then
            git -C "$PROJECT_DIR" pull --ff-only -q && ok "обновлён до $(git -C "$PROJECT_DIR" log --oneline -1)"
        else
            warn "в проекте есть незакоммиченные изменения — обновление пропущено:"
            git -C "$PROJECT_DIR" status --short | sed 's/^/         /'
        fi
    fi
elif $CHECK_ONLY; then
    die "проект ещё не скачан — запустите скрипт без --check."
else
    REPO_URL="${REPO_URL:-$DEFAULT_REPO}"
    git clone "$REPO_URL" "$PROJECT_DIR" || die "git clone $REPO_URL"
    ok "проект скачан"
fi
cd "$PROJECT_DIR" || die "нет папки $PROJECT_DIR"
REPO_SLUG="$(printf '%s' "$REPO_URL" | sed -E 's#^.*github\.com[:/]##; s#\.git$##')"

# Task 6: a GitHub repository we can push to.
CAN_PUSH=""
[ -n "$GH_LOGIN" ] && CAN_PUSH="$(gh api "repos/$REPO_SLUG" --jq .permissions.push 2>/dev/null)"
if [ "$CAN_PUSH" = "true" ]; then
    ok "права на push в $REPO_SLUG есть"
    mark 6 "✅ репозиторий github.com/$REPO_SLUG"
elif [ -n "$GH_LOGIN" ] && ! $CHECK_ONLY; then
    warn "у аккаунта $GH_LOGIN нет прав на push в $REPO_SLUG"
    if ask "Создать свой репозиторий $GH_LOGIN/iot-dashboard и переключиться на него?" y; then
        gh repo view "$GH_LOGIN/iot-dashboard" >/dev/null 2>&1 \
            || gh repo create "$GH_LOGIN/iot-dashboard" --public -d "Arduino IoT dashboard" \
            || die "gh repo create"
        REPO_SLUG="$GH_LOGIN/iot-dashboard"
        REPO_URL="https://github.com/$REPO_SLUG.git"
        git remote set-url origin "$REPO_URL"
        git push -u origin main || die "git push в $REPO_URL"
        ok "код опубликован в $REPO_URL"
        mark 6 "✅ репозиторий github.com/$REPO_SLUG"
    else
        mark 6 "⚠️ нет прав на push в $REPO_SLUG"
    fi
else
    mark 6 "⚠️ GitHub не подключён"
fi

# Python environment (system Python of Ubuntu, NOT the Windows .venv).
if .venv/bin/python -c "import flask, paho.mqtt, numpy, requests, bs4, pytest" 2>/dev/null; then
    ok "Python-окружение готово ($(.venv/bin/python --version))"
elif $CHECK_ONLY; then
    warn "Python-окружение .venv не готово"
else
    [ -x .venv/bin/python ] || python3 -m venv .venv || die "python3 -m venv"
    .venv/bin/python -m pip install -q --upgrade pip
    .venv/bin/python -m pip install -q --retries 10 --timeout 60 \
        -r requirements.txt numpy requests beautifulsoup4 || die "pip install"
    ok "Python-окружение установлено"
fi
PY="$PROJECT_DIR/.venv/bin/python"

# =============================================================================
step "4. Автотесты (Task 5)"
# =============================================================================

if [ -x "$PY" ] && "$PY" agent.py --test > /tmp/iot-tests.log 2>&1; then
    TESTS="$(grep -o '^\.*' /tmp/iot-tests.log | tr -d '\n' | wc -c) тестов"
    ok "py_compile + pytest ($TESTS) + smoke-тест Flask"
    mark 5 "✅ $TESTS прошли без брокера и Arduino"
else
    warn "проверки не прошли:"; tail -20 /tmp/iot-tests.log 2>/dev/null | sed 's/^/         /'
    mark 5 "❌ тесты не прошли"
fi

# =============================================================================
step "5. Ollama, модели и aider (Task 3)"
# =============================================================================

if ! have ollama && ! $CHECK_ONLY; then
    need_sudo
    curl -fsSL https://ollama.com/install.sh | sh || die "установка Ollama"
fi
if have ollama; then
    systemctl is-active --quiet ollama || { $CHECK_ONLY || { need_sudo; sudo systemctl enable --now ollama; }; }
    if wait_for 30 curl -sf http://127.0.0.1:11434/api/version; then
        ok "Ollama работает"
        for model in $OLLAMA_MODELS; do
            if ollama list | awk '{print $1}' | grep -qx "$model\(:latest\)\?"; then
                ok "модель $model есть"
            elif $CHECK_ONLY; then
                warn "нет модели $model"
            else
                ollama pull "$model" && ok "модель $model скачана"
            fi
        done
    else
        warn "Ollama не отвечает на 127.0.0.1:11434"
    fi
else
    warn "Ollama не установлена"
fi

if have aider; then
    ok "$(aider --version 2>/dev/null | tail -1)"
elif $CHECK_ONLY; then
    warn "aider не установлен"
else
    have uv || curl -LsSf https://astral.sh/uv/install.sh | sh
    # aider needs Python <= 3.12; uv brings its own 3.12.
    uv tool install --python 3.12 aider-chat || die "установка aider"
    ok "aider установлен"
fi

# =============================================================================
step "6. Задание 1: MQTT-брокер $MQTT_HOST:$MQTT_PORT"
# =============================================================================

if timeout 3 bash -c "</dev/tcp/$MQTT_HOST/$MQTT_PORT" 2>/dev/null; then
    ok "брокер доступен (вы в сети лаборатории)"
    RUN_PROBE=false
    if [ -f docs/mqtt_payloads.md ]; then
        ok "отчёт docs/mqtt_payloads.md уже есть"
        if ! $CHECK_ONLY && ask "Снять данные с Arduino заново?" n; then RUN_PROBE=true; fi
    elif $CHECK_ONLY; then
        warn "отчёта docs/mqtt_payloads.md ещё нет"
    else
        RUN_PROBE=true
    fi
    if $RUN_PROBE; then
        info "Слушаю 5 топиков 60 секунд..."
        "$PY" mqtt_probe.py --seconds 60 || warn "mqtt_probe.py завершился с ошибкой"
        if [ -f docs/mqtt_payloads.md ]; then
            echo; cat docs/mqtt_payloads.md; echo
            info "Проверьте единицы измерения. Если нужно — поправьте файл"
            info "$PROJECT_DIR/docs/mqtt_payloads.md (и UNITS в sensors.py)."
            $INTERACTIVE && read -r -p "  ?    Нажмите Enter, когда всё верно... " _ </dev/tty
            git add docs/mqtt_payloads.md sensors.py
            if ! git diff --cached --quiet; then
                git commit -q -m "MQTT payload report (Task 1)" && git push -q origin main \
                    && ok "отчёт опубликован на GitHub"
            fi
        fi
    fi
    [ -f docs/mqtt_payloads.md ] && mark 1 "✅ docs/mqtt_payloads.md" || mark 1 "❌ отчёта нет"
else
    warn "брокер недоступен — это нормально вне сети лаборатории"
    if [ -f docs/mqtt_payloads.md ]; then
        mark 1 "✅ docs/mqtt_payloads.md (снят ранее)"
    else
        mark 1 "⏳ запустите скрипт в сети лаборатории"
    fi
fi

# =============================================================================
step "7. Задание 2: база знаний RAG"
# =============================================================================

NEED_INDEX=false
if [ ! -f knowledge.json ]; then
    NEED_INDEX=true
elif [ -n "$(find docs -name '*.md' -newer knowledge.json 2>/dev/null)" ]; then
    NEED_INDEX=true
fi
if ! curl -sf http://127.0.0.1:11434/api/version >/dev/null; then
    warn "Ollama недоступна — индекс и поиск пропущены"
    mark 2 "❌ Ollama недоступна"
else
    if $NEED_INDEX; then
        if $CHECK_ONLY; then
            warn "индекс knowledge.json отсутствует или устарел"
        else
            info "Строю индекс (скачивание документации + эмбеддинги, несколько минут)..."
            "$PY" agent.py --index | tail -10 || warn "индексация не удалась"
        fi
    else
        ok "индекс knowledge.json актуален"
    fi
    if [ -f knowledge.json ]; then
        for q in "How do I reconnect paho mqtt client automatically?" \
                 "How to test a Flask JSON endpoint with pytest" \
                 "thread safe shared dictionary with a lock"; do
            info "Запрос: $q"
            "$PY" agent.py --query "$q" 2>/dev/null | grep '^Retrieved' | head -2 | sed 's/^/         /'
        done
        mark 2 "✅ $(python3 -c 'import json;print(len(json.load(open("knowledge.json"))))') фрагментов, поиск работает"
    else
        mark 2 "❌ индекса нет"
    fi
fi
mark 3 "✅ агент: генерация, тесты, исправление, y/n, push"
have aider || mark 3 "❌ aider не установлен"

# =============================================================================
step "8. Jenkins (Task 7)"
# =============================================================================

permalink() { awk -v k="$1" '$1 == k {print $2}' "$JOB_DIR/builds/permalinks" 2>/dev/null; }
build_done_since() { local n; n="$(permalink lastCompletedBuild)"; [ "${n:-0}" -ge "$1" ]; }
job_url_in_config() {
    { cat "$JOB_DIR/config.xml" 2>/dev/null || sudo -n cat "$JOB_DIR/config.xml" 2>/dev/null; } \
        | grep -o '<url>[^<]*</url>' | head -1 | sed 's#</\?url>##g'
}

# One-time Jenkins init script (admin user on a fresh Jenkins + the job).
jenkins_init() {  # jenkins_init <configureSecurity true|false> <password>
    sudo install -d -o jenkins -g jenkins "$JENKINS_HOME/init.groovy.d"
    {
        printf 'configureSecurity=%s\n' "$1"
        printf 'adminUser=%s\n' "$JENKINS_USER"
        printf 'adminPassword=%s\n' "$2"
        printf 'repoUrl=%s\n' "$REPO_URL"
        printf 'jobName=%s\n' "$JENKINS_JOB"
    } | sudo install -m 600 -o jenkins -g jenkins /dev/stdin "$JENKINS_HOME/init.groovy.d/iot-setup.properties"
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
if (!propsFile.exists()) { return }
def props = new Properties()
propsFile.withInputStream { props.load(it) }
try {
    if (props.configureSecurity == "true") {
        def realm = jenkins.securityRealm instanceof HudsonPrivateSecurityRealm \
            ? jenkins.securityRealm : new HudsonPrivateSecurityRealm(false)
        def user = hudson.model.User.getById(props.adminUser, false)
        if (user == null) {
            realm.createAccount(props.adminUser, props.adminPassword)
        } else {
            user.addProperty(HudsonPrivateSecurityRealm.Details.fromPlainPassword(props.adminPassword))
            user.save()
        }
        jenkins.securityRealm = realm
        def strategy = new FullControlOnceLoggedInAuthorizationStrategy()
        strategy.allowAnonymousRead = false
        jenkins.authorizationStrategy = strategy
        InstallUtil.saveLastExecVersion()
        println "[iot-setup] password for '${props.adminUser}' set"
    }
    def scm = new GitSCM(GitSCM.createRepoList(props.repoUrl, null),
                         [new BranchSpec("*/main")], null, null, [])
    def job = jenkins.getItem(props.jobName)
    if (job == null) {
        job = jenkins.createProject(WorkflowJob, props.jobName)
        job.definition = new CpsScmFlowDefinition(scm, "Jenkinsfile")
        job.save()
        job.scheduleBuild2(5)   // registers the pollSCM trigger
        println "[iot-setup] job '${props.jobName}' created"
    } else if (job.definition?.scm?.userRemoteConfigs?.getAt(0)?.url != props.repoUrl) {
        job.definition = new CpsScmFlowDefinition(scm, "Jenkinsfile")
        job.save()
        job.scheduleBuild2(5)
        println "[iot-setup] job '${props.jobName}' now uses ${props.repoUrl}"
    }
    jenkins.save()
} finally {
    propsFile.delete()
    new File(dir, "iot-setup.groovy").delete()
}
GROOVY
}

restart_jenkins() {
    sudo systemctl daemon-reload
    sudo systemctl restart jenkins
    wait_for 300 bash -c "curl -s -o /dev/null -w '%{http_code}' $JENKINS_URL/login | grep -qE '200|403'" \
        || die "Jenkins не запустился: sudo journalctl -u jenkins"
}

read_new_password() {
    local p1 p2
    $INTERACTIVE || die "нужен пароль Jenkins — запустите скрипт в окне терминала."
    while true; do
        read -r -s -p "  ?    Новый пароль для Jenkins ($JENKINS_USER): " p1 </dev/tty; echo
        read -r -s -p "  ?    Повторите: " p2 </dev/tty; echo
        if [ -n "$p1" ] && [ "$p1" = "$p2" ]; then NEW_PASS="$p1"; return; fi
        warn "пароли пустые или не совпадают"
    done
}

JENKINS_OK=false
if ! pkg_installed jenkins; then
    if $CHECK_ONLY; then
        warn "Jenkins не установлен"
    else
        need_sudo
        info "Устанавливаю Jenkins (Java 21)..."
        sudo DEBIAN_FRONTEND=noninteractive apt-get install -y fontconfig openjdk-21-jre-headless || die "Java"
        sudo install -d -m 0755 /etc/apt/keyrings
        sudo curl -fsSL -o /etc/apt/keyrings/jenkins-keyring.asc https://pkg.jenkins.io/debian-stable/jenkins.io-2026.key
        echo "deb [signed-by=/etc/apt/keyrings/jenkins-keyring.asc] https://pkg.jenkins.io/debian-stable binary/" \
            | sudo tee /etc/apt/sources.list.d/jenkins.list >/dev/null
        sudo apt-get update -y
        sudo DEBIAN_FRONTEND=noninteractive apt-get install -y jenkins || die "установка Jenkins"
    fi
fi

if pkg_installed jenkins; then
    CHANGED=false
    if ! id -nG jenkins | grep -qw docker && ! $CHECK_ONLY; then
        need_sudo; sudo usermod -aG docker jenkins; CHANGED=true
    fi

    missing_plugins=()
    for p in $JENKINS_PLUGINS; do
        ls "$JENKINS_HOME/plugins/$p".[jh]pi >/dev/null 2>&1 || missing_plugins+=("$p")
    done
    if [ ${#missing_plugins[@]} -eq 0 ]; then
        ok "плагины Jenkins установлены"
    elif $CHECK_ONLY; then
        warn "не хватает плагинов: ${missing_plugins[*]}"
    else
        need_sudo
        info "Ставлю плагины: ${missing_plugins[*]}"
        sudo systemctl stop jenkins || true
        JPM_URL=$(curl -fsSL https://api.github.com/repos/jenkinsci/plugin-installation-manager-tool/releases/latest \
            | grep -o '"browser_download_url": *"[^"]*\.jar"' | head -1 | cut -d'"' -f4)
        [ -n "$JPM_URL" ] || die "не найден plugin-installation-manager"
        JPM_JAR=$(mktemp --suffix=.jar); curl -fsSL -o "$JPM_JAR" "$JPM_URL"; chmod 644 "$JPM_JAR"
        sudo -u jenkins java -jar "$JPM_JAR" --war /usr/share/java/jenkins.war \
            --plugin-download-directory "$JENKINS_HOME/plugins" --plugins "${missing_plugins[@]}" || die "плагины"
        rm -f "$JPM_JAR"
        CHANGED=true
    fi

    # Skip the setup wizard.
    if [ ! -f /etc/systemd/system/jenkins.service.d/override.conf ] && ! $CHECK_ONLY; then
        need_sudo
        sudo install -d /etc/systemd/system/jenkins.service.d
        printf '[Service]\nEnvironment="JAVA_OPTS=-Djava.awt.headless=true -Djenkins.install.runSetupWizard=false"\n' \
            | sudo tee /etc/systemd/system/jenkins.service.d/override.conf >/dev/null
        CHANGED=true
    fi

    # Admin password: fresh Jenkins -> choose one; existing -> verify, reset if forgotten.
    FRESH=false
    sudo -n test -f "$JENKINS_HOME/jenkins.install.InstallUtil.lastExecVersion" 2>/dev/null \
        || [ -f "$JENKINS_HOME/jenkins.install.InstallUtil.lastExecVersion" ] || FRESH=true
    JOB_MISSING=false
    [ -d "$JOB_DIR" ] || JOB_MISSING=true
    JOB_URL="$(job_url_in_config)"
    URL_CHANGED=false
    [ -n "$JOB_URL" ] && [ "$JOB_URL" != "$REPO_URL" ] && URL_CHANGED=true

    if ! $CHECK_ONLY && { $FRESH || $JOB_MISSING || $URL_CHANGED; }; then
        need_sudo
        NEW_PASS=""
        if $FRESH; then read_new_password; fi
        jenkins_init "$FRESH" "$NEW_PASS"
        unset NEW_PASS
        CHANGED=true
    fi

    if $CHANGED; then
        info "Перезапускаю Jenkins..."
        restart_jenkins
        sudo rm -f "$JENKINS_HOME/init.groovy.d/iot-setup."*
    elif ! systemctl is-active --quiet jenkins; then
        $CHECK_ONLY && warn "Jenkins не запущен" || { need_sudo; sudo systemctl enable --now jenkins; restart_jenkins; }
    fi

    if curl -s -o /dev/null -w '%{http_code}' "$JENKINS_URL/login" | grep -qE '200|403'; then
        ok "Jenkins работает: $JENKINS_URL"
        JENKINS_OK=true
    else
        warn "Jenkins не отвечает на $JENKINS_URL"
    fi

    # Check that the user knows the password (offer a reset otherwise).
    if $JENKINS_OK && ! $CHECK_ONLY && ! $INTERACTIVE; then
        info "(нет терминала — проверка пароля Jenkins пропущена)"
    elif $JENKINS_OK && ! $CHECK_ONLY; then
        read -r -s -p "  ?    Пароль Jenkins для '$JENKINS_USER' (Enter — если забыли): " JPASS </dev/tty; echo
        code="000"
        [ -n "$JPASS" ] && code=$(curl -s -o /dev/null -w '%{http_code}' -u "$JENKINS_USER:$JPASS" "$JENKINS_URL/whoAmI/api/json")
        if [ "$code" = "200" ]; then
            ok "пароль Jenkins верный"
        elif ask "Пароль не подошёл. Сбросить пароль Jenkins?" y; then
            need_sudo
            read_new_password
            JPASS="$NEW_PASS"
            jenkins_init true "$NEW_PASS"
            unset NEW_PASS
            restart_jenkins
            sudo rm -f "$JENKINS_HOME/init.groovy.d/iot-setup."*
            ok "пароль Jenkins изменён (логин: $JENKINS_USER)"
        else
            JPASS=""
        fi
    fi
fi

# Start a build through the Jenkins API (password login needs a CSRF crumb).
jenkins_build_now() {
    local jar crumb code
    jar="$(mktemp)"
    crumb="$(curl -s -u "$JENKINS_USER:$JPASS" -c "$jar" "$JENKINS_URL/crumbIssuer/api/json" \
        | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d["crumbRequestField"] + ":" + d["crumb"])' 2>/dev/null)"
    code="$(curl -s -o /dev/null -w '%{http_code}' -u "$JENKINS_USER:$JPASS" -b "$jar" \
        -H "$crumb" -X POST "$JENKINS_URL/job/$JENKINS_JOB/build")"
    rm -f "$jar"
    [ "$code" = "201" ]
}

LAST_OK="$(permalink lastSuccessfulBuild)"; LAST_DONE="$(permalink lastCompletedBuild)"
BUILD_FAILED=false
if [ -z "$LAST_DONE" ] || [ "$LAST_DONE" = "-1" ]; then
    warn "сборок Jenkins ещё не было"
    BUILD_FAILED=true
elif [ "$LAST_OK" = "$LAST_DONE" ]; then
    ok "последняя сборка #$LAST_DONE успешна"
else
    warn "последняя сборка #$LAST_DONE упала (последняя успешная: #$LAST_OK)"
    info "Лог: $JENKINS_URL/job/$JENKINS_JOB/$LAST_DONE/console"
    BUILD_FAILED=true
fi
if $BUILD_FAILED && ! $CHECK_ONLY && [ -n "${JPASS:-}" ] && ask "Запустить сборку Jenkins заново?" y; then
    next=$(( ${LAST_DONE:-0} + 1 )); [ "$next" -lt 1 ] && next=1
    if jenkins_build_now; then
        info "Сборка #$next запущена, жду результат (до 10 минут)..."
        if wait_for 600 build_done_since "$next" && [ "$(permalink lastSuccessfulBuild)" -ge "$next" ]; then
            ok "сборка #$next успешна"
            BUILD_FAILED=false; LAST_OK="$next"
        else
            warn "сборка не удалась: $JENKINS_URL/job/$JENKINS_JOB/lastBuild/console"
        fi
    else
        warn "не удалось запустить сборку через API — нажмите Build Now в $JENKINS_URL/job/$JENKINS_JOB/"
    fi
fi
unset JPASS

APP_HEALTH="$(curl -s -m 5 "$APP_URL/health" 2>/dev/null)"
if [ -n "$APP_HEALTH" ]; then
    ok "дашборд работает: $APP_URL  $APP_HEALTH"
    if $BUILD_FAILED; then
        mark 7 "⚠️ последняя сборка упала, работает #${LAST_OK:-?}"
    else
        mark 7 "✅ сборка #${LAST_OK:-?} задеплоена, автопроверка GitHub каждые 2 мин"
    fi
    mark 4 "✅ дашборд $APP_URL"
else
    warn "дашборд на $APP_URL не отвечает"
    mark 7 "❌ нет работающего деплоя"
    mark 4 "❌ дашборд не отвечает"
fi

# =============================================================================
step "9. Задания 3, 4, 8: разработка через AI-агента"
# =============================================================================

run_agent() {
    if [ -n "$(git status --porcelain)" ]; then
        warn "агенту нужна чистая рабочая папка, сейчас есть изменения:"
        git status --short | sed 's/^/         /'
        if ask "Откатить эти изменения до последнего коммита?" n; then
            git checkout -- . && git clean -fd -q
        else
            return
        fi
    fi
    echo
    info "Примеры задач (агент по умолчанию правит app.py):"
    info "  Add a /api/sensors endpoint that returns the list of supported sensor names."
    info "Для изменений в дашборде запустите:  python agent.py --edit templates/index.html"
    info "Одна попытка модели на процессоре занимает несколько минут."
    echo
    local before last next
    before="$(git rev-parse HEAD)"
    last="$(permalink lastCompletedBuild)"
    next=$(( ${last:-0} + 1 ))
    "$PY" agent.py </dev/tty
    if [ "$(git rev-parse HEAD)" != "$before" ] && [ "$(git rev-parse origin/main 2>/dev/null)" = "$(git rev-parse HEAD)" ]; then
        ok "изменения опубликованы на GitHub"
        info "Жду, пока Jenkins сам заметит коммит и задеплоит (до 6 минут)..."
        if wait_for 360 build_done_since "$next"; then
            last="$(permalink lastSuccessfulBuild)"
            if [ "${last:-0}" -ge "$next" ]; then
                ok "Jenkins: сборка #$(permalink lastSuccessfulBuild) успешна, приложение обновлено: $APP_URL"
                mark 8 "✅ промпт → код → тесты → GitHub → Jenkins → $APP_URL"
            else
                warn "сборка Jenkins упала: $JENKINS_URL/job/$JENKINS_JOB/lastBuild/console"
            fi
        else
            warn "Jenkins ещё не закончил: $JENKINS_URL/job/$JENKINS_JOB/"
        fi
    fi
}

if $CHECK_ONLY; then
    info "(в режиме --check агент не запускается)"
elif ask "Запустить AI-агента сейчас (python agent.py)?" n; then
    run_agent
else
    info "Позже:  cd $PROJECT_DIR && .venv/bin/python agent.py"
    info "или снова запустите этот скрипт."
fi
[ -z "${STATUS[8]:-}" ] && mark 8 "⏳ запустите агента (шаг 9) в сети лаборатории"

# =============================================================================
step "Итог"
# =============================================================================

titles=(
    [1]="MQTT data investigation"
    [2]="RAG knowledge base"
    [3]="AI Coding Agent"
    [4]="Application"
    [5]="Automated tests"
    [6]="GitHub and Docker"
    [7]="Jenkins CI/CD"
    [8]="Demonstration"
)
for t in 1 2 3 4 5 6 7 8; do
    printf '  Task %s  %-24s %s\n' "$t" "${titles[$t]}" "${STATUS[$t]:-?}"
done
echo
info "Дашборд:  $APP_URL"
info "Jenkins:  $JENKINS_URL  (логин: $JENKINS_USER)"
info "Проект:   $PROJECT_DIR  (в Windows: \\\\wsl\$\\${WSL_DISTRO_NAME:-Ubuntu}${PROJECT_DIR//\//\\})"
