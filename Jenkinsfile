// CI/CD pipeline for the Arduino IoT dashboard (Linux Jenkins agent with Docker).
// Job type: "Pipeline script from SCM" pointing at the GitHub repository.

pipeline {
    agent any

    // Detect new commits on GitHub: poll every ~2 minutes.
    // (With a public Jenkins URL you can use a GitHub webhook instead:
    //  triggers { githubPush() } )
    triggers {
        pollSCM('H/2 * * * *')
    }

    options {
        disableConcurrentBuilds()
        timestamps()
    }

    environment {
        IMAGE     = 'iot-dashboard'
        CONTAINER = 'iot-dashboard'
        APP_PORT  = '5000'
        MQTT_HOST = '192.168.232.253'
        MQTT_PORT = '1883'
    }

    stages {
        stage('1. Checkout from GitHub') {
            steps {
                checkout scm
                sh 'git log -1 --oneline'
            }
        }

        stage('2. Validate Python syntax') {
            steps {
                sh 'python3 -m py_compile config.py sensors.py mqtt_client.py app.py tests/*.py'
            }
        }

        stage('3. Automated tests') {
            steps {
                sh '''
                    python3 -m venv .venv
                    . .venv/bin/activate
                    pip install --quiet --retries 10 --timeout 60 --upgrade pip
                    pip install --quiet --retries 10 --timeout 60 -r requirements.txt
                    python -m pytest --junitxml=test-results.xml
                '''
            }
            post {
                always {
                    junit testResults: 'test-results.xml', allowEmptyResults: true
                }
            }
        }

        stage('4. Build Docker image') {
            steps {
                sh 'docker build -t ${IMAGE}:${BUILD_NUMBER} -t ${IMAGE}:latest .'
            }
        }

        stage('5. Deploy') {
            steps {
                sh '''
                    docker rm -f ${CONTAINER} || true
                    docker run -d --name ${CONTAINER} \
                        --restart unless-stopped \
                        -p ${APP_PORT}:5000 \
                        -e MQTT_HOST=${MQTT_HOST} \
                        -e MQTT_PORT=${MQTT_PORT} \
                        ${IMAGE}:${BUILD_NUMBER}
                '''
            }
        }

        stage('6. Verify availability') {
            steps {
                // Checked from inside the container, so it works even when
                // Jenkins itself runs in a container.
                sh '''
                    for i in $(seq 1 20); do
                        if docker exec ${CONTAINER} python -c "import urllib.request,sys; r=urllib.request.urlopen('http://127.0.0.1:5000/health', timeout=2); sys.exit(0 if r.status == 200 else 1)"; then
                            echo "Application is available"
                            docker exec ${CONTAINER} python -c "import urllib.request; print(urllib.request.urlopen('http://127.0.0.1:5000/api/status').read().decode())"
                            exit 0
                        fi
                        sleep 3
                    done
                    echo "Application did not become available"
                    docker logs ${CONTAINER} || true
                    exit 1
                '''
            }
        }
    }

    post {
        success {
            echo "Deployed build ${BUILD_NUMBER}: http://<jenkins-host>:${APP_PORT}/"
        }
        failure {
            echo 'Pipeline failed. If it failed before the Deploy stage, the previous container is still running.'
        }
    }
}
