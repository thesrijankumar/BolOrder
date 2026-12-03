// Jenkinsfile — CI/CD for BolOrder.
//
// Flow: checkout → frontend build → backend checks → build images → scan → push
//       → manual approval → deploy backend (SSM) → deploy frontend (SSM) → smoke test
//
// Replace every value marked TODO before the first run.
// Infra assumptions are described in deploy/DEPLOYMENT.md.

pipeline {
    agent any

    options {
        timestamps()
        disableConcurrentBuilds()
        timeout(time: 45, unit: 'MINUTES')
        buildDiscarder(logRotator(numToKeepStr: '20'))
    }

    environment {
        AWS_REGION        = 'ap-south-1'                          // TODO: your region
        AWS_ACCOUNT_ID    = '123456789012'                        // TODO: your account id
        ECR_REGISTRY      = "${AWS_ACCOUNT_ID}.dkr.ecr.${AWS_REGION}.amazonaws.com"
        APP_INSTANCE_ID   = 'i-0123456789abcdef0'                 // TODO: app EC2 instance id
        ARTIFACT_BUCKET   = 'bolorder-artifacts-123456789012'     // TODO: S3 bucket for frontend builds
        PUBLIC_URL        = 'https://app.example.com'             // TODO: your domain
        VITE_API_BASE_URL = 'https://app.example.com/api'         // baked into the frontend at build time
    }

    stages {

        stage('Prepare') {
            steps {
                script {
                    env.IMAGE_TAG = sh(script: 'git rev-parse --short=7 HEAD', returnStdout: true).trim()
                }
                echo "Building release ${env.IMAGE_TAG}"
            }
        }

        stage('Frontend: lint & build') {
            steps {
                dir('frontend') {
                    sh 'npm ci'
                    sh 'npm run lint'
                    sh 'npm run build'
                    sh 'tar -czf ../frontend-${IMAGE_TAG}.tar.gz -C dist .'
                }
            }
        }

        stage('Backend: syntax checks') {
            // There are no automated tests yet. Add a test stage here when they exist.
            steps {
                sh 'find ms1-core-api/src -name "*.js" -print0 | xargs -0 -n1 node --check'
                sh 'python3 -m compileall -q ms2/app'
            }
        }

        stage('Build images') {
            steps {
                sh 'aws ecr get-login-password --region $AWS_REGION | docker login --username AWS --password-stdin $ECR_REGISTRY'
                sh 'docker build --target runtime -t $ECR_REGISTRY/bolorder-ms1:$IMAGE_TAG ms1-core-api'
                sh 'docker build --target migrate -t $ECR_REGISTRY/bolorder-ms1-migrate:$IMAGE_TAG ms1-core-api'
                sh 'docker build -t $ECR_REGISTRY/bolorder-ms2:$IMAGE_TAG ms2'
            }
        }

        stage('Scan images') {
            steps {
                // Fails only on CRITICAL issues that have a fix available.
                // Widen --severity once the team is ready to act on HIGH findings.
                sh '''
                  for img in bolorder-ms1 bolorder-ms2; do
                    docker run --rm -v /var/run/docker.sock:/var/run/docker.sock \
                      aquasec/trivy:latest image \
                      --severity CRITICAL --ignore-unfixed --exit-code 1 \
                      $ECR_REGISTRY/$img:$IMAGE_TAG
                  done
                '''
            }
        }

        stage('Push artifacts') {
            steps {
                sh '''
                  docker push $ECR_REGISTRY/bolorder-ms1:$IMAGE_TAG
                  docker push $ECR_REGISTRY/bolorder-ms1-migrate:$IMAGE_TAG
                  docker push $ECR_REGISTRY/bolorder-ms2:$IMAGE_TAG
                  aws s3 cp frontend-$IMAGE_TAG.tar.gz s3://$ARTIFACT_BUCKET/frontend/$IMAGE_TAG.tar.gz
                '''
            }
        }

        stage('Approve production deploy') {
            steps {
                input message: "Deploy ${env.IMAGE_TAG} to production?", ok: 'Deploy'
            }
        }

        stage('Deploy backend') {
            steps {
                sh "bash ./deploy/scripts/ssm-run.sh ${env.APP_INSTANCE_ID} 'AWS_REGION=${env.AWS_REGION} bash /opt/bolorder/repo/deploy/scripts/deploy-backend.sh ${env.IMAGE_TAG}'"
            }
        }

        stage('Deploy frontend') {
            steps {
                sh "bash ./deploy/scripts/ssm-run.sh ${env.APP_INSTANCE_ID} 'bash /opt/bolorder/repo/deploy/scripts/deploy-frontend.sh ${env.IMAGE_TAG} ${env.ARTIFACT_BUCKET}'"
            }
        }

        stage('Smoke test') {
            steps {
                sh 'curl -fsS $PUBLIC_URL/api/health'
                sh 'curl -fsS -o /dev/null -w "%{http_code}" $PUBLIC_URL/ | grep -q 200'
            }
        }
    }

    post {
        success {
            echo "Released ${env.IMAGE_TAG} to ${env.PUBLIC_URL}"
        }
        failure {
            echo 'Pipeline failed. Check which stage failed. To roll back, rerun "Deploy backend" and "Deploy frontend" with an older IMAGE_TAG (an earlier git SHA).'
        }
    }
}
