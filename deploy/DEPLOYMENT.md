# BolOrder — Production Deployment on AWS EC2

This guide takes the BolOrder repo from "runs on my laptop" to a production setup:
Docker for the backend, a Jenkins pipeline for CI/CD, the frontend served by nginx
straight from the EC2 host, and logs, metrics and alerts in CloudWatch.

Read sections 1–3 first. Then work through the phases in order. Each step says what to
do and how to check that it worked. Values in `CAPITALS` or `example.com` are placeholders.

---

## 0. Architecture

```
                         Internet
                            │ HTTPS :443  (Let's Encrypt cert)
┌───────────────────────────▼──────────────────────────────────────────┐
│  EC2 "bolorder-app"  (Ubuntu 24.04, t3.large, Elastic IP)            │
│                                                                      │
│  nginx :80/:443                                                      │
│    /          → /var/www/bolorder/current   (React build, static)    │
│    /api/*     → 127.0.0.1:3000                                       │
│                                                                      │
│  Docker network "backend"                                            │
│    ms1 (Express API) :3000 ───────────►  ms2 (FastAPI + Whisper)     │
│    published to loopback only            :8000, NOT published        │
└──────────────────────────────────────────────────────────────────────┘
        ▲  deploy via AWS SSM (no SSH needed)
┌───────┴──────────────────────────────────────────────────────────────┐
│  EC2 "bolorder-ci"  (Ubuntu 24.04, t3.medium)                        │
│  Jenkins (in Docker): build → test → scan → push → approve → deploy  │
└──────────────────────────────────────────────────────────────────────┘

Images: ECR      Frontend artifacts: S3      Logs & metrics: CloudWatch
Errors: Sentry   Database: Supabase (external, unchanged)
```

---

## 1. Decisions (change them before you start if you disagree)

| Topic | Choice | Why |
|---|---|---|
| Region | `ap-south-1` (Mumbai) | Close to users in India. Check that your Supabase project is in a nearby region too. |
| Backend runtime | Docker Compose on one EC2 | Simple to run and to reason about. ECS/EKS is overkill at this size. |
| Frontend runtime | Static build served by nginx on the same EC2 | Matches your request. No Vercel. Same-origin `/api` means no CORS issues. |
| CI/CD | Jenkins on its own EC2, Docker-based | Jenkins is what you asked for. Keeping it on a separate box stops builds from starving the app. |
| Deploy transport | AWS Systems Manager Run Command | No SSH keys in Jenkins and no port 22 open to the internet. |
| Image registry | ECR, tags = git SHA, immutable | Every release can be traced to a commit, and rolled back. |
| Database | Keep **Supabase** for now | Zero migration risk. Move to RDS later (see §9.5). |
| Logs | Docker `awslogs` driver → CloudWatch Logs | Logs survive instance loss and can be searched with Logs Insights. |
| Metrics & alarms | CloudWatch agent + alarms → SNS email | Native AWS, no extra servers to run. |
| Error tracking | Sentry (already wired in code) | Already in both services. Just set the DSN. |
| TLS | Let's Encrypt via certbot, auto-renewing | Free and standard. |

---

## 2. What changed in the repo

I made these changes while preparing the repo. Review and commit them.

| File | Change | Why |
|---|---|---|
| `ms1-core-api/Dockerfile` | **New.** Multi-stage: `runtime` and `migrate` targets | Production image, plus a one-off migration image |
| `ms1-core-api/.dockerignore` | **New** | Keeps `.env`, `node_modules` and uploads out of the image |
| `ms2/Dockerfile` | **New** (the file was empty) | Python 3.13 image, non-root user, one worker |
| `ms2/.dockerignore` | **New** | Keeps `.env`, test audio and temp files out of the image |
| `ms2/requirements.txt` | **Re-encoded** from UTF-16 to UTF-8 | Docker and some tools choke on UTF-16. All 78 pins are unchanged. |
| `ms1-core-api/src/services/email.service.js` | **Bug fix.** Pass SES credentials only when set | With blank keys the SDK can't fall back to the EC2 instance role, so OTP emails fail in production |
| `Jenkinsfile` | **New** (repo root) | The pipeline |
| `deploy/docker-compose.prod.yml` | **New** | Backend stack on EC2 |
| `deploy/nginx/*` | **New** | Site config, API proxy snippet, login rate limit |
| `deploy/scripts/*` | **New** | `deploy-backend.sh`, `deploy-frontend.sh` (run on EC2), `ssm-run.sh` (run in Jenkins) |
| `deploy/jenkins/Dockerfile` | **New** | Jenkins with docker CLI, AWS CLI, Node 20 |
| `deploy/cloudwatch-agent.json` | **New** | Host metrics and nginx logs |
| `deploy/env/*.example` | **New** | Templates for the production env files |
| `deploy/aws/*.json` | **New** | Least-privilege IAM policies for the two EC2 roles |

---

## 3. Before you start

- [ ] An AWS account where you have admin access. Turn on MFA for the root user.
- [ ] A domain you control (for example `app.example.com`). You'll add one DNS A record.
- [ ] The repo pushed to GitHub (private is fine).
- [ ] Your Supabase **Session pooler** connection string (port 5432). Not port 6543.
- [ ] An LLM API key (OpenAI, Gemini, Claude, and so on).
- [ ] Optional: a Sentry DSN. Optional but recommended: an SES-verified sender address for OTP emails.
- [ ] AWS CLI v2 and the Session Manager plugin installed on your laptop, with a profile that has admin rights:
  ```bash
  aws configure sso            # or: aws configure
  aws sts get-caller-identity  # confirm you're in the right account
  ```

---

## Phase 1 — Repo and branches

### 1.1 Commit the deployment work

```bash
cd BolOrder-main
git checkout -b feature/production-deploy
git add -A
git status                   # check nothing unexpected (no .env files!)
git commit -m "Add Docker, Jenkins pipeline and EC2 deploy scripts"
git push -u origin feature/production-deploy
```

Open a pull request and merge it into `main`. The pipeline deploys from `main`.

### 1.2 Protect `main`

GitHub → repo **Settings → Branches → Add rule** for `main`:
- Require a pull request before merging
- Require status checks (add the Jenkins check once it exists)

### 1.3 Replace the placeholders

Search the repo for placeholders and set real values:

```bash
grep -rn "example.com\|123456789012\|i-0123456789abcdef0\|bolorder-artifacts-123456789012" . \
  --exclude-dir=node_modules
```

You'll fill these in as you go through Phase 2. Commit the final values to the repo.
Account IDs and instance IDs are not secrets, so committing them is fine.

---

## Phase 2 — AWS foundations

Set a shell variable for the region and account so the commands below are copy-paste ready:

```bash
export AWS_REGION=ap-south-1
export AWS_ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
echo "Account: $AWS_ACCOUNT_ID  Region: $AWS_REGION"
```

### 2.1 Cost guard

Console → **Billing → Budgets → Create budget**: set a monthly cost budget with an email alert at 80%.
Two on-demand instances of the sizes used here (`t3.large` and `t3.medium`, plus storage) cost roughly
$120–150 a month in `ap-south-1` before data transfer. That's a rough figure, so check the AWS Pricing
Calculator for current rates. Stopping the CI host when you're not building cuts the bill.

### 2.2 Security groups

Find your default VPC and write down its ID:

```bash
export VPC_ID=$(aws ec2 describe-vpcs --filters Name=isDefault,Values=true --query 'Vpcs[0].VpcId' --output text)
export MY_IP=$(curl -s https://checkip.amazonaws.com)/32
```

Create the app group:

```bash
APP_SG=$(aws ec2 create-security-group --group-name bolorder-app --description "BolOrder app host" --vpc-id $VPC_ID --query GroupId --output text)
aws ec2 authorize-security-group-ingress --group-id $APP_SG --protocol tcp --port 80  --cidr 0.0.0.0/0
aws ec2 authorize-security-group-ingress --group-id $APP_SG --protocol tcp --port 443 --cidr 0.0.0.0/0
echo "APP_SG=$APP_SG"
```

Create the CI group. It gets **no inbound rules**. You'll reach Jenkins through SSM port forwarding (§4.3):

```bash
CI_SG=$(aws ec2 create-security-group --group-name bolorder-ci --description "BolOrder Jenkins host" --vpc-id $VPC_ID --query GroupId --output text)
echo "CI_SG=$CI_SG"
```

Port 22 is closed by default on both groups. You don't need it because you'll use SSM Session Manager.
If you want SSH as a backup path, add `--protocol tcp --port 22 --cidr $MY_IP` to `bolorder-app`.

### 2.3 IAM roles

Trust policy for EC2:

```bash
cat > /tmp/trust-ec2.json <<'EOF'
{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"ec2.amazonaws.com"},"Action":"sts:AssumeRole"}]}
EOF
```

**App role** (`bolorder-app-role`):

```bash
aws iam create-role --role-name bolorder-app-role --assume-role-policy-document file:///tmp/trust-ec2.json
aws iam attach-role-policy --role-name bolorder-app-role --policy-arn arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore
aws iam attach-role-policy --role-name bolorder-app-role --policy-arn arn:aws:iam::aws:policy/CloudWatchAgentServerPolicy

# Custom policy: ECR pull + read frontend artifacts. Substitute your account ID first.
sed "s/123456789012/$AWS_ACCOUNT_ID/g" deploy/aws/app-instance-policy.json > /tmp/app-policy.json
aws iam put-role-policy --role-name bolorder-app-role --policy-name bolorder-app-inline --policy-document file:///tmp/app-policy.json

aws iam create-instance-profile --instance-profile-name bolorder-app-profile
aws iam add-role-to-instance-profile --instance-profile-name bolorder-app-profile --role-name bolorder-app-role
```

**CI role** (`bolorder-ci-role`). Create the role and instance profile now. Add its inline policy in §2.8, once the app instance ID exists:

```bash
aws iam create-role --role-name bolorder-ci-role --assume-role-policy-document file:///tmp/trust-ec2.json
aws iam attach-role-policy --role-name bolorder-ci-role --policy-arn arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore

aws iam create-instance-profile --instance-profile-name bolorder-ci-profile
aws iam add-role-to-instance-profile --instance-profile-name bolorder-ci-profile --role-name bolorder-ci-role
```

The `sed` commands replace the account ID in the policy files. The bucket name and ECR ARNs use the
account ID too, so they're covered.

### 2.4 ECR repositories

```bash
for repo in bolorder-ms1 bolorder-ms1-migrate bolorder-ms2; do
  aws ecr create-repository --repository-name $repo \
    --image-tag-mutability IMMUTABLE \
    --image-scanning-configuration scanOnPush=true
done

cat > /tmp/ecr-lifecycle.json <<'EOF'
{"rules":[{"rulePriority":1,"description":"Keep the last 30 images","selection":{"tagStatus":"any","countType":"imageCountMoreThan","countNumber":30},"action":{"type":"expire"}}]}
EOF
for repo in bolorder-ms1 bolorder-ms1-migrate bolorder-ms2; do
  aws ecr put-lifecycle-policy --repository-name $repo --lifecycle-policy-text file:///tmp/ecr-lifecycle.json
done
```

`IMMUTABLE` tags are deliberate. Each build gets a unique SHA tag, so nothing can be overwritten.

### 2.5 S3 bucket for frontend builds

```bash
export ARTIFACT_BUCKET=bolorder-artifacts-$AWS_ACCOUNT_ID
aws s3api create-bucket --bucket $ARTIFACT_BUCKET --region $AWS_REGION \
  --create-bucket-configuration LocationConstraint=$AWS_REGION
aws s3api put-public-access-block --bucket $ARTIFACT_BUCKET \
  --public-access-block-configuration BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true
aws s3api put-bucket-encryption --bucket $ARTIFACT_BUCKET \
  --server-side-encryption-configuration '{"Rules":[{"ApplyServerSideEncryptionByDefault":{"SSEAlgorithm":"AES256"}}]}'
aws s3api put-bucket-lifecycle-configuration --bucket $ARTIFACT_BUCKET --lifecycle-configuration \
  '{"Rules":[{"ID":"expire-old-frontend","Status":"Enabled","Filter":{"Prefix":"frontend/"},"Expiration":{"Days":60}}]}'
```

### 2.6 Elastic IPs (fixed addresses for DNS and for allow-listing)

```bash
APP_EIP=$(aws ec2 allocate-address --domain vpc --query AllocationId --output text)
CI_EIP=$(aws ec2 allocate-address --domain vpc --query AllocationId --output text)
echo "APP_EIP=$APP_EIP  CI_EIP=$CI_EIP"
```

Keep the allocation IDs. You'll attach them in §2.8.

### 2.7 Ubuntu AMI ID

```bash
export AMI_ID=$(aws ssm get-parameter \
  --name /aws/service/canonical/ubuntu/server/24.04/stable/current/amd64/hvm/ebs-gp3/ami-id \
  --query Parameter.Value --output text)
echo $AMI_ID
```

### 2.8 Launch the two instances

Create the SSH key pair as an emergency backup. Store the `.pem` file somewhere safe:

```bash
aws ec2 create-key-pair --key-name bolorder --query KeyMaterial --output text > ~/bolorder.pem
chmod 400 ~/bolorder.pem
```

**App host.** `t3.large` (8 GB RAM). Whisper plus LangGraph needs the RAM.

```bash
APP_INSTANCE_ID=$(aws ec2 run-instances \
  --image-id $AMI_ID --instance-type t3.large --key-name bolorder \
  --security-group-ids $APP_SG \
  --iam-instance-profile Name=bolorder-app-profile \
  --block-device-mappings 'DeviceName=/dev/sda1,Ebs={VolumeSize=40,VolumeType=gp3,Encrypted=true}' \
  --metadata-options 'HttpTokens=required,HttpPutResponseHopLimit=2' \
  --tag-specifications 'ResourceType=instance,Tags=[{Key=Name,Value=bolorder-app}]' \
  --query 'Instances[0].InstanceId' --output text)
echo "APP_INSTANCE_ID=$APP_INSTANCE_ID"
```

**CI host.** `t3.medium`.

```bash
CI_INSTANCE_ID=$(aws ec2 run-instances \
  --image-id $AMI_ID --instance-type t3.medium --key-name bolorder \
  --security-group-ids $CI_SG \
  --iam-instance-profile Name=bolorder-ci-profile \
  --block-device-mappings 'DeviceName=/dev/sda1,Ebs={VolumeSize=30,VolumeType=gp3,Encrypted=true}' \
  --metadata-options 'HttpTokens=required,HttpPutResponseHopLimit=2' \
  --tag-specifications 'ResourceType=instance,Tags=[{Key=Name,Value=bolorder-ci}]' \
  --query 'Instances[0].InstanceId' --output text)
echo "CI_INSTANCE_ID=$CI_INSTANCE_ID"
```

Two details matter here:
- `HttpPutResponseHopLimit=2` lets **containers** reach the instance metadata service. Without it, the containers can't get the role's credentials. MS1 needs them for SES, and Jenkins needs them for ECR and SSM.
- `HttpTokens=required` enforces IMDSv2, which closes a common credential-theft route.

Associate the Elastic IPs:

```bash
aws ec2 associate-address --instance-id $APP_INSTANCE_ID --allocation-id $APP_EIP
aws ec2 associate-address --instance-id $CI_INSTANCE_ID  --allocation-id $CI_EIP
aws ec2 describe-addresses --allocation-ids $APP_EIP --query 'Addresses[0].PublicIp' --output text
```

Note the app's public IP. You'll point DNS at it in §3.8.

Now give the CI role its inline policy, using the real account ID and app instance ID:

```bash
sed -e "s/123456789012/$AWS_ACCOUNT_ID/g" \
    -e "s/i-0123456789abcdef0/$APP_INSTANCE_ID/g" \
    deploy/aws/jenkins-instance-policy.json > /tmp/ci-policy.json
aws iam put-role-policy --role-name bolorder-ci-role --policy-name bolorder-ci-inline --policy-document file:///tmp/ci-policy.json
```

### 2.9 Check that SSM sees both instances

Wait about two minutes, then:

```bash
aws ssm describe-instance-information \
  --query 'InstanceInformationList[].[InstanceId,PingStatus,PlatformName]' --output table
```

Both should show `Online`. If an instance is missing, check that the IAM role is attached and the
AMI includes the SSM agent. Open Systems Manager → Fleet Manager in the console for a clearer message.

---

## Phase 3 — App host setup (`bolorder-app`)

Connect through SSM (no key needed). This requires the Session Manager plugin:

```bash
aws ssm start-session --target $APP_INSTANCE_ID
```

Everything in Phase 3 runs inside that session, as the `ssm-user`. Switch to root for setup:
`sudo -i`. The commands below assume you're root.

### 3.1 OS basics

```bash
apt-get update && apt-get upgrade -y
timedatectl set-timezone Asia/Kolkata
apt-get install -y unattended-upgrades git jq curl unzip ca-certificates

# Swap, as a safety net against memory spikes during Whisper model load
fallocate -l 2G /swapfile && chmod 600 /swapfile && mkswap /swapfile && swapon /swapfile
echo '/swapfile none swap sw 0 0' >> /etc/fstab
```

### 3.2 Docker Engine and Compose

```bash
install -m 0755 -d /etc/apt/keyrings
curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
chmod a+r /etc/apt/keyrings/docker.asc
echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu $(. /etc/os-release && echo $VERSION_CODENAME) stable" > /etc/apt/sources.list.d/docker.list
apt-get update
apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
systemctl enable --now docker

# Log rotation for the host Docker daemon (container logs go to CloudWatch, this is a backstop)
cat > /etc/docker/daemon.json <<'EOF'
{"log-driver":"json-file","log-opts":{"max-size":"10m","max-file":"3"}}
EOF
systemctl restart docker
docker version --format '{{.Server.Version}}' && docker compose version
```

### 3.3 AWS CLI v2

```bash
cd /tmp && curl -fsSL "https://awscli.amazonaws.com/awscli-exe-linux-x86_64.zip" -o awscliv2.zip
unzip -q awscliv2.zip && ./aws/install && rm -rf aws awscliv2.zip
aws --version
aws sts get-caller-identity   # should show the bolorder-app-role ARN, not an error
```

If `get-caller-identity` fails, the instance profile isn't attached or the IMDS hop limit is wrong.
Check it in the console: EC2 → instance → Actions → Security → Modify instance metadata options.

### 3.4 nginx and certbot

```bash
apt-get install -y nginx certbot
mkdir -p /var/www/certbot /var/www/bolorder/releases
```

### 3.5 Create the folder layout

```bash
mkdir -p /opt/bolorder/env /opt/bolorder/repo
touch /opt/bolorder/deploy-history.log
```

### 3.6 Give the host read access to the repo (deploy key)

```bash
ssh-keygen -t ed25519 -C bolorder-app -f /root/.ssh/github_bolorder -N ""
cat /root/.ssh/github_bolorder.pub
```

GitHub → repo **Settings → Deploy keys → Add deploy key**. Paste the public key. Leave
**write access off**.

```bash
cat >> /root/.ssh/config <<'EOF'
Host github.com
  IdentityFile /root/.ssh/github_bolorder
  IdentitiesOnly yes
EOF
ssh-keyscan github.com >> /root/.ssh/known_hosts
git clone git@github.com:YOUR-ORG/YOUR-REPO.git /opt/bolorder/repo
cd /opt/bolorder/repo && git log --oneline -1
```

### 3.7 Create the production env files

Copy the templates from the repo, then edit them. The files must stay on the server only.

```bash
cp /opt/bolorder/repo/deploy/env/ms1.env.example /opt/bolorder/env/ms1.env
cp /opt/bolorder/repo/deploy/env/ms2.env.example /opt/bolorder/env/ms2.env
chmod 600 /opt/bolorder/env/*.env
chown root:root /opt/bolorder/env/*.env
```

Generate the two secrets once, then paste them into **both** files:

```bash
openssl rand -hex 32   # → MS2_SERVICE_SECRET (same value in ms1.env and ms2.env)
openssl rand -hex 48   # → JWT_SECRET (ms1.env only)
```

Edit with `nano /opt/bolorder/env/ms1.env` and `nano /opt/bolorder/env/ms2.env`. Fill in:

| File | Keys to set |
|---|---|
| `ms1.env` | `CORS_ORIGIN`, `DATABASE_URL`, `JWT_SECRET`, `MS2_SERVICE_SECRET`, `SHOP_CREATION_PASSCODE`, `AWS_SES_FROM_EMAIL`, `SENTRY_DSN` (optional). Leave `AWS_ACCESS_KEY_ID` and `AWS_SECRET_ACCESS_KEY` **blank**. |
| `ms2.env` | `API_KEY`, `MODEL_PROVIDER`, `MODEL_NAME`, `MS2_SERVICE_SECRET`, `SENTRY_DSN` (optional) |

Supabase: if you use network restrictions, add the app's Elastic IP to the allow list
(Supabase Dashboard → Project Settings → Database → Network restrictions).

### 3.8 Set up nginx and the TLS certificate

Point DNS first. At your DNS provider, create an **A record** for `app.example.com` that points
to the app Elastic IP from §2.8. Wait until `dig +short app.example.com` returns that IP.

Start with a temporary HTTP-only config so certbot can answer the challenge:

```bash
cat > /etc/nginx/sites-available/bolorder-bootstrap.conf <<'EOF'
server {
    listen 80;
    server_name app.example.com;
    location /.well-known/acme-challenge/ { root /var/www/certbot; }
    location / { return 200 "bootstrap"; }
}
EOF
ln -sf /etc/nginx/sites-available/bolorder-bootstrap.conf /etc/nginx/sites-enabled/
rm -f /etc/nginx/sites-enabled/default
nginx -t && systemctl reload nginx

certbot certonly --webroot -w /var/www/certbot -d app.example.com \
  --agree-tos -m you@example.com --no-eff-email
```

Install the real config and the shared proxy snippet:

```bash
mkdir -p /etc/nginx/snippets
cp /opt/bolorder/repo/deploy/nginx/bolorder-api-proxy.conf /etc/nginx/snippets/
cp /opt/bolorder/repo/deploy/nginx/bolorder.conf /etc/nginx/sites-available/bolorder.conf
rm -f /etc/nginx/sites-enabled/bolorder-bootstrap.conf /etc/nginx/sites-available/bolorder-bootstrap.conf
ln -sf /etc/nginx/sites-available/bolorder.conf /etc/nginx/sites-enabled/
nginx -t && systemctl reload nginx
```

Reload nginx automatically after each certificate renewal:

```bash
mkdir -p /etc/letsencrypt/renewal-hooks/deploy
printf '#!/bin/sh\nsystemctl reload nginx\n' > /etc/letsencrypt/renewal-hooks/deploy/reload-nginx.sh
chmod +x /etc/letsencrypt/renewal-hooks/deploy/reload-nginx.sh
certbot renew --dry-run
```

Note: nginx will return 502 or 404 until the first deploy runs (§5). That's expected.

---

## Phase 4 — CI host setup (`bolorder-ci`) and Jenkins

### 4.1 Connect and install Docker

```bash
aws ssm start-session --target $CI_INSTANCE_ID
sudo -i
```

Run §3.1 (OS basics, skip swap if you like), §3.2 (Docker) and §3.3 (AWS CLI) on this host too.

### 4.2 Clone the repo

Add the deploy key approach from §3.6 on this host, or use a GitHub personal access token, then:

```bash
git clone git@github.com:YOUR-ORG/YOUR-REPO.git /opt/bolorder-ci-repo
cd /opt/bolorder-ci-repo
```

### 4.3 Build and run Jenkins

```bash
docker build -t bolorder-jenkins deploy/jenkins
docker volume create jenkins_home
DOCKER_GID=$(getent group docker | cut -d: -f3)

docker run -d --name jenkins --restart unless-stopped \
  -p 8080:8080 \
  -v jenkins_home:/var/jenkins_home \
  -v /var/run/docker.sock:/var/run/docker.sock \
  --group-add "$DOCKER_GID" \
  bolorder-jenkins

docker logs jenkins 2>&1 | tail -3
docker exec jenkins cat /var/jenkins_home/secrets/initialAdminPassword
```

Port 8080 is published on the host but **not open** in the security group. Reach it through
SSM port forwarding from your laptop, in a new terminal:

```bash
aws ssm start-session --target $CI_INSTANCE_ID \
  --document-name AWS-StartPortForwardingSession \
  --parameters '{"portNumber":["8080"],"localPortNumber":["8080"]}'
```

Open `http://localhost:8080` and paste the initial admin password.

### 4.4 Configure Jenkins

1. **Install suggested plugins.** Then create the first admin user.
2. **Credentials** (only if the repo is private): Manage Jenkins → Credentials → add a GitHub
   personal access token (read-only `Contents`) with ID `github-token`.
3. **New Item** → name `bolorder-prod` → **Pipeline** → OK.
4. Pipeline → **Definition:** Pipeline script from SCM. **SCM:** Git. **Repository URL:**
   your repo. **Credentials:** `github-token` if needed. **Branch:** `*/main`.
   **Script Path:** `Jenkinsfile`.
5. Build Triggers: tick **Poll SCM** with schedule `H/5 * * * *`. Good enough for now.
   Use a GitHub webhook later, once Jenkins has a public HTTPS URL.
6. Save.

### 4.5 Check the tools inside Jenkins

```bash
docker exec -u jenkins jenkins docker ps       # must work (socket permission check)
docker exec -u jenkins jenkins aws --version
docker exec -u jenkins jenkins aws sts get-caller-identity
docker exec -u jenkins jenkins node -v
```

If `docker ps` says "permission denied", the `--group-add` GID doesn't match the host's `docker` group.
Re-run `getent group docker` on the host and recreate the container.

### 4.6 Fill in the Jenkinsfile

In `Jenkinsfile`, replace the TODO values:

- `AWS_ACCOUNT_ID`, `APP_INSTANCE_ID`, `ARTIFACT_BUCKET`, `PUBLIC_URL`, `VITE_API_BASE_URL`

Commit and push. The job picks it up on the next poll.

---

## Phase 5 — First deploy

### 5.1 Run the pipeline

Jenkins → `bolorder-prod` → **Build Now**.

The stages run in this order:

| Stage | What happens |
|---|---|
| Prepare | Computes the release tag (the 7-char git SHA) |
| Frontend: lint & build | `npm ci`, lint (warnings allowed, errors fail), `vite build` with the production API URL |
| Backend: syntax checks | `node --check` on all MS1 source, `compileall` on MS2 |
| Build images | MS1 runtime, MS1 migrate, MS2 |
| Scan images | Trivy: fails on CRITICAL vulnerabilities that have a fix |
| Push artifacts | Images to ECR, frontend tarball to S3 |
| **Approve production deploy** | **Waits for you.** Click **Deploy** |
| Deploy backend | Over SSM: pulls images, runs migrations, starts ms2 then ms1, waits for health |
| Deploy frontend | Over SSM: unpacks the release and switches the symlink atomically |
| Smoke test | `curl` on `/api/health` and on the homepage |

The first build takes 10–20 minutes. The first MS2 start downloads the Whisper model (about 500 MB for `small`).

### 5.2 Create the first admin user (once)

The first deploy creates the schema but no users. Create the admin account once:

```bash
# On bolorder-app, as root. This session doesn't have your laptop's variables, so set them here.
export AWS_REGION=ap-south-1
export ECR_REGISTRY="$(aws sts get-caller-identity --query Account --output text).dkr.ecr.$AWS_REGION.amazonaws.com"
export IMAGE_TAG=$(git -C /opt/bolorder/repo rev-parse --short=7 HEAD)
cd /opt/bolorder/repo/deploy
docker compose -f docker-compose.prod.yml exec ms1 node scripts/seed-admin.js
```

`seed-admin.js` creates `admin@vofm.com` with the password `Admin@123`. **Log in and change the
password at once.** Do not run `src/database/seeds/seed.js` in production. It loads demo data for every
role, and all those accounts use the password `Password@123`.

### 5.3 Verify

From your laptop:

```bash
curl -s https://app.example.com/api/health
curl -s https://app.example.com/api/health/ai     # 200 = MS2 reachable from MS1
curl -sI https://app.example.com/ | head -1       # HTTP/2 200
```

Then open `https://app.example.com`, log in, and try a voice order end to end.
The browser should only ever call `/api/...` on the same origin.

---

## Phase 6 — Logging

### 6.1 Backend logs (already wired)

Both containers send their logs to CloudWatch through the `awslogs` driver in
`docker-compose.prod.yml`. Each service has its own stream:

- Log group `/bolorder/backend`, stream `ms1`: Express request logs as JSON (morgan)
- Log group `/bolorder/backend`, stream `ms2`: FastAPI request and app logs as JSON

Set a retention period. Otherwise logs are kept forever and the bill grows:

```bash
aws logs put-retention-policy --log-group-name /bolorder/backend --retention-in-days 30
```

Each request has an `X-Request-ID` that nginx sets and both services carry forward.
To trace one request across the stack, filter both streams on the same `id`.

### 6.2 Nginx logs and host metrics (CloudWatch agent)

On `bolorder-app`:

```bash
cd /tmp
wget https://amazoncloudwatch-agent-ap-south-1.s3.ap-south-1.amazonaws.com/ubuntu/amd64/latest/amazon-cloudwatch-agent.deb
dpkg -i amazon-cloudwatch-agent.deb
/opt/aws/amazon-cloudwatch-agent/bin/amazon-cloudwatch-agent-ctl \
  -a fetch-config -m ec2 \
  -c file:/opt/bolorder/repo/deploy/cloudwatch-agent.json -s
/opt/aws/amazon-cloudwatch-agent/bin/amazon-cloudwatch-agent-ctl -a status
```

Status should read `running`. Metrics land in the `BolOrder` namespace. Nginx logs land in
`/bolorder/nginx/access` and `/bolorder/nginx/error`.

### 6.3 Useful Logs Insights queries

CloudWatch → Logs Insights → select `/bolorder/backend`:

```
# Server errors in the last hour
fields @timestamp, @logStream, status, method, url, id
| filter status >= 500
| sort @timestamp desc
| limit 100
```

```
# Slowest requests
fields @timestamp, @logStream, url, duration_ms, status
| filter ispresent(duration_ms)
| sort duration_ms desc
| limit 50
```

```
# Everything for one request ID (paste the X-Request-ID from the browser's network tab)
fields @timestamp, @logStream, @message
| filter @message like /PASTE-REQUEST-ID-HERE/
| sort @timestamp asc
```

---

## Phase 7 — Monitoring and alerting

### 7.1 Notification topic

```bash
TOPIC_ARN=$(aws sns create-topic --name bolorder-alerts --query TopicArn --output text)
aws sns subscribe --topic-arn $TOPIC_ARN --protocol email --notification-endpoint you@example.com
# Click the confirmation link in the email.
```

### 7.2 Alarms

```bash
# Host CPU over 80% for 10 minutes
aws cloudwatch put-metric-alarm --alarm-name bolorder-app-cpu-high \
  --namespace AWS/EC2 --metric-name CPUUtilization \
  --dimensions Name=InstanceId,Value=$APP_INSTANCE_ID \
  --statistic Average --period 300 --evaluation-periods 2 \
  --threshold 80 --comparison-operator GreaterThanThreshold \
  --alarm-actions $TOPIC_ARN

# Failed EC2 status checks (hardware or OS problems)
aws cloudwatch put-metric-alarm --alarm-name bolorder-app-status-failed \
  --namespace AWS/EC2 --metric-name StatusCheckFailed \
  --dimensions Name=InstanceId,Value=$APP_INSTANCE_ID \
  --statistic Maximum --period 60 --evaluation-periods 2 \
  --threshold 0 --comparison-operator GreaterThanThreshold \
  --alarm-actions $TOPIC_ARN

# Memory over 85% (metric from the CloudWatch agent; if the alarm shows "no data", check the dimensions in the console)
aws cloudwatch put-metric-alarm --alarm-name bolorder-app-mem-high \
  --namespace BolOrder --metric-name mem_used_percent \
  --dimensions Name=InstanceId,Value=$APP_INSTANCE_ID \
  --statistic Average --period 300 --evaluation-periods 2 \
  --threshold 85 --comparison-operator GreaterThanThreshold \
  --alarm-actions $TOPIC_ARN
```

Disk usage: create an alarm in the console on `disk_used_percent` in the `BolOrder` namespace
(over 80%). The CLI needs the full dimension set, which is easier to pick in the console.

### 7.3 Server-error alarm from the logs

Turn 5xx responses into a metric, then alarm on it:

```bash
aws logs put-metric-filter --log-group-name /bolorder/backend \
  --filter-name ms-server-errors \
  --filter-pattern '{ $.status >= 500 }' \
  --metric-transformations metricName=ServerErrors,metricNamespace=BolOrder,metricValue=1

aws cloudwatch put-metric-alarm --alarm-name bolorder-5xx-spike \
  --namespace BolOrder --metric-name ServerErrors \
  --statistic Sum --period 300 --evaluation-periods 1 \
  --threshold 5 --comparison-operator GreaterThanOrEqualToThreshold \
  --treat-missing-data notBreaching --alarm-actions $TOPIC_ARN
```

### 7.4 External uptime check

CloudWatch only sees the inside of AWS. Add a free external monitor (UptimeRobot, Better Stack or
similar) with two HTTPS checks, every 5 minutes:
- `https://app.example.com/api/health`
- `https://app.example.com/api/health/ai` (fails if MS2 is down, and that breaks voice orders)

### 7.5 Error tracking (Sentry)

Set `SENTRY_DSN` in `ms1.env` and `ms2.env`, then redeploy.

Privacy: both services currently send personal data to Sentry (`sendDefaultPii: true` in
`ms1-core-api/src/app.js` and `send_default_pii=True` in `ms2/app/main.py`). Set both to `false`
unless you need IP addresses and user details in error reports.

---

## Phase 8 — Hardening checklist

Tick these off before you tell users about the site.

- [ ] Changed the password of `admin@vofm.com`. Created your own admin user.
- [ ] Confirmed no demo users exist in production (`seed.js` never ran).
- [ ] The demo seed (`ms1-core-api/src/database/seeds/seed.js`) has never been run against production.
- [ ] `ms1.env` and `ms2.env` are `chmod 600`, owned by root, and not in git.
- [ ] `MS2_SERVICE_SECRET` is at least 32 random bytes and identical in both env files.
- [ ] `JWT_SECRET` is at least 48 random bytes.
- [ ] Security group `bolorder-ci` has no inbound rules. Port 22 is closed or limited to your IP.
- [ ] MS2 has no published port. Check: `docker compose ps` shows nothing for ms2 on the host.
- [ ] IMDSv2 is required on both instances (`HttpTokens=required`).
- [ ] Root MFA is on. Nobody uses root account access keys.
- [ ] Automatic security updates are on: `dpkg-reconfigure -plow unattended-upgrades`.
- [ ] Backups: EBS snapshots of the app volume through Data Lifecycle Manager (console → EC2 → Lifecycle Manager, daily, keep 7).
- [ ] Supabase backups are enabled for your plan. Check the dashboard.
- [ ] The Jenkins admin password is changed, and Jenkins is reached only through SSM port forwarding.

---

## Phase 9 — Day-2 operations

### 9.1 Ship a change

1. Open a PR, get it reviewed, merge to `main`.
2. Jenkins picks it up within 5 minutes. Watch the build.
3. When the pipeline reaches **Approve production deploy**, check the build output, then click **Deploy**.
4. Check the smoke test result and the Logs Insights `status >= 500` query.

### 9.2 Roll back

Each release is tagged with its commit SHA and stays in ECR and S3 for weeks. To roll back, run both
deploy steps with the old SHA from your laptop (replace `OLD_SHA`):

```bash
aws ssm send-command --instance-ids $APP_INSTANCE_ID --document-name AWS-RunShellScript \
  --parameters "commands=[\"AWS_REGION=$AWS_REGION bash /opt/bolorder/repo/deploy/scripts/deploy-backend.sh OLD_SHA\",\"bash /opt/bolorder/repo/deploy/scripts/deploy-frontend.sh OLD_SHA $ARTIFACT_BUCKET\"]"
```

The `deploy-backend.sh` script checks out the old commit, so the compose file matches the old images.

**Database migrations are forward-only.** Write migrations that the previous release can still run
against. If a release drops a column, roll back the code first and drop the column in a later release.

### 9.3 Check what's deployed

```bash
cat /opt/bolorder/deploy-history.log | tail -5
cd /opt/bolorder/repo/deploy && docker compose -f docker-compose.prod.yml ps
ls -l /var/www/bolorder/current          # symlink → releases/<sha>
```

### 9.4 Restart or inspect a service

```bash
cd /opt/bolorder/repo/deploy
docker compose -f docker-compose.prod.yml restart ms1
docker compose -f docker-compose.prod.yml ps
```

Use CloudWatch for logs, because `docker logs` doesn't work with the `awslogs` driver. For a quick look
on the host, use `journalctl -u docker` and `journalctl -u nginx`.

### 9.5 Move the database to RDS (later)

When you're ready to leave Supabase:
1. Create RDS PostgreSQL in the same VPC, in a private subnet, with no public access.
2. Restore a dump: `pg_dump` from Supabase, then `psql` into RDS.
3. Change `DATABASE_URL` in `ms1.env`. Then set `ssl: { rejectUnauthorized: true }` in `db.js`
   with the RDS CA bundle, which is safer than the current `rejectUnauthorized: false`.
4. Turn on automated backups and Multi-AZ if the budget allows.

### 9.6 Disk and cleanup

- The deploy script runs `docker image prune`. Old images go automatically.
- `ms1-uploads` holds audio files. The code deletes them after processing on the normal paths, but not on
  every error path. Check its size once a month:
  `docker system df -v | grep ms1-uploads`

---

## Phase 10 — Troubleshooting

| Symptom | Likely cause | Check / fix |
|---|---|---|
| Pipeline fails at **Scan images** | CRITICAL CVE in a base image package | Rebuild with a newer base image. Only if there's no fix, add the ID to `.trivyignore` with a reason. |
| Pipeline fails at **Deploy backend**, "Status: Failed" | Something failed on the host | The SSM output is printed in the Jenkins log. Read the first error. |
| `ms2 did not become healthy` | Usually: the Whisper download, a missing `API_KEY`, or the OOM killer | `docker compose logs ms2`. Check the internet route. Check `dmesg \| grep -i kill`. |
| `/api/...` returns 502 | ms1 container not running or not listening on 3000 | `docker compose ps`; `curl -s 127.0.0.1:3000/api/health` |
| Audio upload returns 413 | Over `client_max_body_size` (26 MB) | Raise it in `bolorder.conf`, and check `MAX_FILE_SIZE_MB` in `ms1.env` |
| Voice request times out (504) | LLM or Whisper slower than 180 s | Check `duration_ms` in Logs Insights. Lower the Whisper model size if needed. |
| OTP email fails with "Missing credentials" | Instance role not reachable from the container | Confirm `HttpPutResponseHopLimit=2`, and that `AWS_ACCESS_KEY_ID` is blank in `ms1.env`. |
| Login returns 429 | Rate limit | Wait a minute. Raise the limit in `bolorder.conf` if real users hit it. |
| Frontend shows the old version | Browser cache, or the symlink wasn't switched | Hard-refresh. `ls -l /var/www/bolorder/current`. |
| Browser CORS error | `CORS_ORIGIN` or `CORS_ORIGINS` doesn't match the site | Both env files must list `https://app.example.com` exactly. |
| `git fetch` fails on the host | Deploy key not added to GitHub | §3.6 |
| `fatal: detected dubious ownership` | The repo was cloned as one user and the deploy runs as another | Run everything as root, or `git config --global --add safe.directory /opt/bolorder/repo` |
| Jenkins: `permission denied` on docker | Wrong `--group-add` GID | §4.5 |
| ECR push denied | Jenkins role missing a permission, or the repo name differs | §2.3 and the `bolorder-ms*` names in the Jenkinsfile |

---

## Known issues in the code (not fixed here)

These are real problems I found while reading the code. They need decisions from you, so I didn't change them.

1. **Broken AI route.** `ms1-core-api/src/services/ai.service.js` calls `POST {FASTAPI_BASE_URL}/api/process-audio`.
   That route doesn't exist in MS2. The real route is `/api/v1/conversation/audio`. The orders controller
   (`orders.controller.js` line 107) still calls this legacy service, so that endpoint will fail.
   Either update it to the real route or remove it if it's unused.
2. **Default credentials.** `seed-admin.js` creates `admin@vofm.com / Admin@123`. `seed.js` creates demo users
   that all share `Password@123`. Don't run either in production without changing the passwords right away.
3. **Weak DB TLS check.** `db.js` uses `ssl: { rejectUnauthorized: false }`, which accepts any certificate.
   This is common with Supabase, but it's a weakness. See §9.5 for the RDS path.
4. **Personal data sent to Sentry.** `sendDefaultPii: true` in MS1 and `send_default_pii=True` in MS2. See §7.5.
5. **MS2 holds sessions in memory.** That's why it runs with exactly one worker. A restart drops active
   voice conversations, and you can't scale MS2 horizontally until sessions move to Redis or similar.
6. **No automated tests.** The pipeline only checks syntax. Add a test stage once you have tests.
7. **Frontend lint warnings.** `npm run lint` passes with 6 warnings (unused variables). They don't block
   the build, but clean them up when you touch those files.
8. **Frontend chunk size.** The bundle is over 500 kB. That's a performance warning, not an error. Code-split
   the larger pages later.

---

## What was verified, and what wasn't

Checked here, in the build sandbox:

- MS1 production dependencies install from `package-lock.json`, and all `src/` files pass `node --check`.
- MS2 `requirements.txt` installs on Python 3.13 and the core modules import (FastAPI, LangGraph, faster-whisper, pydantic-settings).
- The MS1 SES change loads without credentials set.
- Frontend `npm ci`, `npm run lint` (exit 0, warnings only) and `npm run build` succeed. The production API URL is baked into the bundle.
- `docker-compose.prod.yml` parses with the real Docker Compose v5 parser, and the overrides resolve as intended (MS2 is only reachable as `ms2:8000`, MS1 binds to `127.0.0.1:3000`).
- nginx 1.24 (the Ubuntu 24.04 version) accepts `bolorder.conf`. Routing was tested against stub backends: `/api` is proxied with the path intact, unknown frontend routes fall back to `index.html`, HTTP redirects to HTTPS, and the login rate limit returns 429 after the burst.
- The three deploy scripts pass `bash -n`. The MS2 healthcheck command runs.
- All JSON files parse (IAM policies, CloudWatch agent config).

**Not checked, because the sandbox can't reach Docker Hub or real AWS:**

- The Docker image builds (the base images couldn't be pulled). Run `docker build` on the CI host first.
- The `Jenkinsfile` has not run in Jenkins. Its Groovy syntax is unchecked, so expect a small fix on the first run.
- Every AWS CLI command and the SSM deploy flow. Run them in a test account first, or step by step as written.
- Trivy on the real images: the CRITICAL-only gate may need tuning.

---

## Appendix A — File map

```
Jenkinsfile                              CI/CD pipeline (repo root)
ms1-core-api/Dockerfile                  MS1 runtime + migrate images
ms1-core-api/.dockerignore
ms2/Dockerfile                           MS2 image
ms2/.dockerignore
deploy/
  DEPLOYMENT.md                          this guide
  docker-compose.prod.yml                backend stack (runs on app host)
  nginx/bolorder.conf                    site: static frontend + /api proxy
  nginx/bolorder-api-proxy.conf          shared proxy settings
  scripts/deploy-backend.sh              runs on app host (via SSM)
  scripts/deploy-frontend.sh             runs on app host (via SSM)
  scripts/ssm-run.sh                     runs in Jenkins
  jenkins/Dockerfile                     Jenkins image with docker/aws/node
  cloudwatch-agent.json                  host metrics + nginx logs
  env/ms1.env.example                    production env template
  env/ms2.env.example                    production env template
  aws/app-instance-policy.json           IAM: app host
  aws/jenkins-instance-policy.json       IAM: Jenkins host
```

## Appendix B — Quick checklist

1. [ ] Repo changes merged to `main`; placeholders replaced
2. [ ] AWS: security groups, IAM roles and instance profiles, ECR repos, S3 bucket, Elastic IPs
3. [ ] App host: Docker, AWS CLI, nginx, certbot, repo clone, env files, TLS certificate
4. [ ] CI host: Docker, Jenkins container, pipeline job created
5. [ ] SSM shows both instances Online
6. [ ] First pipeline run succeeded and the deploy was approved
7. [ ] Admin password changed; `seed.js` never run
8. [ ] Log retention set; CloudWatch agent running; alarms subscribed to email
9. [ ] External uptime monitor on `/api/health` and `/api/health/ai`
10. [ ] Sentry DSN set and PII setting reviewed
