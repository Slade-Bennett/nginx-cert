pipeline {
    agent { label 'linux-worker' }

    options {
        buildDiscarder(logRotator(numToKeepStr: '20'))
    }

    stages {
        stage('Install Test Dependencies') {
            steps {
                sh 'sudo apt-get update && sudo apt-get install -y shellcheck bats openssl'
            }
        }

        stage('Lint') {
            steps {
                sh '''
                    bash -n nginx-cert.sh
                    shellcheck nginx-cert.sh tests/mocks/*
                '''
            }
        }

        stage('Test') {
            steps {
                // Runs in temporary folders with the fake commands in tests/mocks.
                // It needs no root, no Nginx, and never creates a CA on the worker.
                sh 'bats tests/'
            }
        }
    }

    post {
        failure {
            echo 'Build failed - check the Lint or Test stage output above for the specific error.'
        }
    }
}
