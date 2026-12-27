#!/usr/bin/env bash
# =============================================================================
# build-dragen-ami.sh
#
# Builds a private (BYOL / BioInsight-licensed) DRAGEN FPGA-mode AMI on AWS,
# following "DRAGEN on AWS -> Building your own DRAGEN AMI" (DRAGEN v4.6) and
# AWS "Create an Amazon EBS-backed AMI".
#
# Runs from your local machine. It will:
#   1. Find the latest official Rocky Linux 8.10 x86_64 AMI in your region
#   2. Create a temporary security group allowing SSH from your current IP
#   3. Launch an F2 build instance (f2.6xlarge by default)
#   4. Copy (or download on-instance) the DRAGEN GPG key + RPMs
#   5. Import the key, verify RPM signatures, install edico_driver + dragen-aws
#   6. Install Docker CE + the Amazon ECS agent (ecs-init) so instances can join
#      an AWS Batch / ECS cluster (plain Rocky 8 has neither)
#   7. Create an AMI from the instance and wait until it is available
#   8. Terminate the build instance and remove the temporary security group
#
# NOT automatable (do these first, by hand):
#   - Download the RPMs/GPG key (or "Get Download Link" URLs) from the
#     "DRAGEN - Getting Started" app -> "DRAGEN for AWS FPGA Mode"
#     (BioInsight login required). Download links may expire; use them soon.
#   - Make sure your account has F-instance vCPU quota in the chosen region.
#   - Generate your BioInsight API key (used at run time, NOT baked into AMI).
#
# Requirements locally: bash, aws CLI v2 (configured), ssh, scp, curl.
#
# Usage example:
export REGION=us-east-1
export KEY_NAME=ec2 KEY_FILE=/storage2/fs1/dspencer/Active/spencerlab/users/dhs/keys/ec2.pem
export DRAGEN_RPM=/storage2/fs1/dspencer/Active/spencerlab/apps/dragen/dragen-aws-4.6.2-15.el8.x86_64.rpm
export DRIVER_RPM=/storage2/fs1/dspencer/Active/spencerlab/apps/dragen/edico_driver-1.4.9.3-4.6.2.el8.x86_64.rpm
export GPG_KEY=/storage2/fs1/dspencer/Active/spencerlab/apps/dragen/RPM-GPG-KEY-DRGN-DRAGEN
#   ./build-dragen-ami.sh
#
# DRAGEN_RPM / DRIVER_RPM / GPG_KEY may each be a local path OR an https:// URL
# (e.g. a pre-signed link from the app); URLs are fetched directly on the
# instance, which avoids uploading multi-GB files from your laptop.
# =============================================================================
set -euo pipefail

# ----------------------------- configuration ---------------------------------
REGION="${REGION:-us-east-1}"
INSTANCE_TYPE="${INSTANCE_TYPE:-f2.6xlarge}"
KEY_NAME="${KEY_NAME:?Set KEY_NAME to an existing EC2 key pair name}"
KEY_FILE="${KEY_FILE:?Set KEY_FILE to the private key (.pem) for KEY_NAME}"
DRAGEN_RPM="${DRAGEN_RPM:?Set DRAGEN_RPM (path or https URL)}"
DRIVER_RPM="${DRIVER_RPM:?Set DRIVER_RPM (path or https URL)}"
GPG_KEY="${GPG_KEY:?Set GPG_KEY (path or https URL)}"

SUBNET_ID="${SUBNET_ID:-}"          # optional; default VPC used if empty
SG_ID="${SG_ID:-}"                  # optional; temp SG created if empty
BASE_AMI_ID="${BASE_AMI_ID:-}"      # optional; Rocky 8.10 looked up if empty
ROCKY_OWNER_ID="${ROCKY_OWNER_ID:-792107900819}"   # Rocky Enterprise Software Foundation
ROCKY_NAME_PATTERN="${ROCKY_NAME_PATTERN:-Rocky-8-EC2-Base-8.10*}"
SSH_USER="${SSH_USER:-rocky}"       # Rocky images log in as "rocky"
ROOT_VOL_GB="${ROOT_VOL_GB:-100}"
AMI_NAME="${AMI_NAME:-dragen-4.6-fpga-rocky8-$(date +%Y%m%d-%H%M%S)}"
SET_IMDS_V2="${SET_IMDS_V2:-false}" # true = mark AMI IMDSv2-only (hop limit 2)
KEEP_INSTANCE="${KEEP_INSTANCE:-false}"
IMAGE_TIMEOUT_MIN="${IMAGE_TIMEOUT_MIN:-90}"

# ------------------------------- helpers -------------------------------------
log()  { printf '\n[%s] %s\n' "$(date +%H:%M:%S)" "$*"; }
die()  { printf '\nERROR: %s\n' "$*" >&2; exit 1; }
awsr() { aws --region "$REGION" "$@"; }

WORKDIR="$(mktemp -d)"
INSTANCE_ID=""; CREATED_SG=""; IMAGE_ID=""; IMAGE_DONE=false
SSH_OPTS=(-i "$KEY_FILE" -o StrictHostKeyChecking=accept-new
          -o UserKnownHostsFile="$WORKDIR/known_hosts" -o ConnectTimeout=10
          -o ServerAliveInterval=30)

cleanup() {
  local rc=$?
  set +e
  if [[ -n "$INSTANCE_ID" && "$KEEP_INSTANCE" != "true" ]]; then
    if [[ -n "$IMAGE_ID" && "$IMAGE_DONE" != "true" ]]; then
      log "AMI $IMAGE_ID not confirmed available; leaving instance $INSTANCE_ID running. Terminate it manually once the AMI is available."
    else
      log "Terminating build instance $INSTANCE_ID"
      awsr ec2 terminate-instances --instance-ids "$INSTANCE_ID" >/dev/null
      awsr ec2 wait instance-terminated --instance-ids "$INSTANCE_ID"
      if [[ -n "$CREATED_SG" ]]; then
        log "Deleting temporary security group $CREATED_SG"
        awsr ec2 delete-security-group --group-id "$CREATED_SG" >/dev/null
      fi
    fi
  elif [[ -n "$INSTANCE_ID" ]]; then
    log "KEEP_INSTANCE=true: instance $INSTANCE_ID left running (you are paying for it)."
  fi
  rm -rf "$WORKDIR"
  exit $rc
}
trap cleanup EXIT

is_url() { [[ "$1" =~ ^https?:// ]]; }

# ------------------------------ preflight ------------------------------------
log "Preflight checks"
command -v aws >/dev/null || die "aws CLI not found"
command -v ssh >/dev/null && command -v scp >/dev/null || die "ssh/scp not found"
[[ -r "$KEY_FILE" ]] || die "Cannot read KEY_FILE $KEY_FILE"
for f in "$DRAGEN_RPM" "$DRIVER_RPM" "$GPG_KEY"; do
  is_url "$f" || [[ -r "$f" ]] || die "Not a URL and not readable: $f"
done
awsr sts get-caller-identity --query Account --output text >/dev/null \
  || die "AWS credentials not working"
awsr ec2 describe-key-pairs --key-names "$KEY_NAME" >/dev/null \
  || die "Key pair $KEY_NAME not found in $REGION"
awsr ec2 describe-instance-type-offerings --location-type region \
  --filters "Name=instance-type,Values=$INSTANCE_TYPE" \
  --query 'InstanceTypeOfferings[0].InstanceType' --output text | grep -q "$INSTANCE_TYPE" \
  || die "$INSTANCE_TYPE is not offered in $REGION"

# ------------------------------ base AMI -------------------------------------
if [[ -z "$BASE_AMI_ID" ]]; then
  log "Looking up latest Rocky Linux 8.10 x86_64 AMI in $REGION"
  BASE_AMI_ID=$(awsr ec2 describe-images --owners "$ROCKY_OWNER_ID" \
    --filters "Name=name,Values=$ROCKY_NAME_PATTERN" "Name=architecture,Values=x86_64" \
              "Name=state,Values=available" \
    --query 'sort_by(Images,&CreationDate)[-1].ImageId' --output text)
  [[ "$BASE_AMI_ID" =~ ^ami- ]] || die "Rocky AMI lookup failed; set BASE_AMI_ID manually (see rockylinux.org/download -> AWS AMI)"
fi
ROOT_DEV=$(awsr ec2 describe-images --image-ids "$BASE_AMI_ID" \
  --query 'Images[0].RootDeviceName' --output text)
log "Base AMI: $BASE_AMI_ID (root device $ROOT_DEV)"

# ---------------------------- security group ---------------------------------
if [[ -z "$SG_ID" ]]; then
  if [[ -n "$SUBNET_ID" ]]; then
    VPC_ID=$(awsr ec2 describe-subnets --subnet-ids "$SUBNET_ID" --query 'Subnets[0].VpcId' --output text)
  else
    VPC_ID=$(awsr ec2 describe-vpcs --filters Name=isDefault,Values=true --query 'Vpcs[0].VpcId' --output text)
    [[ "$VPC_ID" =~ ^vpc- ]] || die "No default VPC; set SUBNET_ID (public subnet) or SG_ID"
  fi
  MYIP=$(curl -fsS https://checkip.amazonaws.com | tr -d '[:space:]')
  log "Creating temporary security group in $VPC_ID allowing SSH from $MYIP/32"
  SG_ID=$(awsr ec2 create-security-group --vpc-id "$VPC_ID" \
    --group-name "dragen-ami-build-$(date +%s)" \
    --description "Temporary SSH access for DRAGEN AMI build" \
    --query GroupId --output text)
  CREATED_SG="$SG_ID"
  awsr ec2 authorize-security-group-ingress --group-id "$SG_ID" \
    --protocol tcp --port 22 --cidr "$MYIP/32" >/dev/null
fi

# ---------------------------- launch instance --------------------------------
log "Launching $INSTANCE_TYPE build instance"
NET_ARGS=(--security-group-ids "$SG_ID")
[[ -n "$SUBNET_ID" ]] && NET_ARGS+=(--subnet-id "$SUBNET_ID" --associate-public-ip-address)
INSTANCE_ID=$(awsr ec2 run-instances \
  --image-id "$BASE_AMI_ID" --instance-type "$INSTANCE_TYPE" --key-name "$KEY_NAME" \
  "${NET_ARGS[@]}" \
  --block-device-mappings "[{\"DeviceName\":\"$ROOT_DEV\",\"Ebs\":{\"VolumeSize\":$ROOT_VOL_GB,\"VolumeType\":\"gp3\",\"DeleteOnTermination\":true}}]" \
  --metadata-options "HttpEndpoint=enabled,HttpTokens=required,HttpPutResponseHopLimit=2" \
  --tag-specifications "ResourceType=instance,Tags=[{Key=Name,Value=dragen-ami-build}]" \
  --query 'Instances[0].InstanceId' --output text)
log "Instance $INSTANCE_ID launched; waiting for it to run"
awsr ec2 wait instance-running --instance-ids "$INSTANCE_ID"
HOST=$(awsr ec2 describe-instances --instance-ids "$INSTANCE_ID" \
  --query 'Reservations[0].Instances[0].PublicIpAddress' --output text)
[[ "$HOST" != "None" && -n "$HOST" ]] || die "Instance has no public IP; use a public subnet"
TARGET="$SSH_USER@$HOST"

log "Waiting for SSH on $HOST"
for i in $(seq 1 60); do
  ssh "${SSH_OPTS[@]}" "$TARGET" true 2>/dev/null && break
  [[ $i -eq 60 ]] && die "SSH never became available"
  sleep 10
done

# ------------------------------ stage files ----------------------------------
log "Staging GPG key and RPMs on the instance"
ssh "${SSH_OPTS[@]}" "$TARGET" "mkdir -p ~/dragen-install"
stage() {  # $1 = source (path or URL), $2 = remote filename
  if is_url "$1"; then
    ssh "${SSH_OPTS[@]}" "$TARGET" "curl -fL --retry 3 -o ~/dragen-install/$2 $(printf '%q' "$1")"
  else
    scp "${SSH_OPTS[@]}" "$1" "$TARGET:~/dragen-install/$2"
  fi
}
stage "$GPG_KEY"    "RPM-GPG-KEY-ORGN-DRAGEN"
stage "$DRIVER_RPM" "edico_driver.rpm"
stage "$DRAGEN_RPM" "dragen-aws.rpm"

# ------------------------------ install --------------------------------------
STAGE_DIR="/home/$SSH_USER/dragen-install"

# Phase 1: EPEL (provides dkms) + kernel update, then reboot so that the
# running kernel matches the kernel-devel package DKMS compiles against.
log "Enabling EPEL and updating the kernel"
ssh "${SSH_OPTS[@]}" "$TARGET" 'sudo bash -s' <<'REMOTE'
set -euo pipefail
dnf install -y epel-release
dnf upgrade -y 'kernel*'
REMOTE

log "Rebooting onto the updated kernel"
ssh "${SSH_OPTS[@]}" "$TARGET" 'sudo systemctl reboot' || true
sleep 30
for i in $(seq 1 60); do
  ssh "${SSH_OPTS[@]}" "$TARGET" true 2>/dev/null && break
  [[ $i -eq 60 ]] && die "SSH did not come back after reboot"
  sleep 10
done

# Phase 2: build prerequisites, then driver (built by DKMS) and DRAGEN.
log "Installing DKMS prerequisites, edico_driver and dragen-aws"
ssh "${SSH_OPTS[@]}" "$TARGET" "sudo STAGE_DIR=$STAGE_DIR bash -s" <<'REMOTE'
set -euo pipefail
cd "$STAGE_DIR"
echo "Running kernel: $(uname -r)"
dnf install -y "kernel-devel-$(uname -r)" "kernel-headers-$(uname -r)" \
  gcc make elfutils-libelf-devel dkms mdadm
rpm --import RPM-GPG-KEY-ORGN-DRAGEN
echo "--- Signature check ---"
rpm -K edico_driver.rpm dragen-aws.rpm
dnf install -y ./edico_driver.rpm
echo "--- DKMS status ---"
dkms status
dnf install -y ./dragen-aws.rpm
echo "--- Installed packages ---"
rpm -qa | grep -Ei 'dragen|edico' || true
if command -v dragen >/dev/null 2>&1; then
  dragen --version || echo "WARNING: 'dragen --version' returned non-zero"
else
  echo "WARNING: dragen not on PATH (check /opt/edico/bin)"
fi
REMOTE

# Phase 3: Docker CE + Amazon ECS agent, so AWS Batch instances can join the
# compute environment's ECS cluster. AWS Batch appends ECS_CLUSTER=... to
# /etc/ecs/ecs.config at boot, so it must NOT be set here.
log "Installing Docker CE and the Amazon ECS agent (for AWS Batch)"
ssh "${SSH_OPTS[@]}" "$TARGET" "sudo REGION=$REGION STAGE_DIR=$STAGE_DIR bash -s" <<'REMOTE'
set -euo pipefail

# Docker CE (Docker's EL8 repo works on Rocky 8). --allowerasing replaces any
# podman/runc/buildah that would conflict with containerd.io.
dnf install -y dnf-plugins-core iptables
dnf config-manager --add-repo https://download.docker.com/linux/centos/docker-ce.repo
dnf install -y --allowerasing docker-ce docker-ce-cli containerd.io
systemctl enable --now docker
docker info --format 'Docker {{.ServerVersion}}, cgroup {{.CgroupVersion}}, storage {{.Driver}}'

# Amazon ECS agent init package (same RPM AWS uses for ECS Anywhere on RHEL/CentOS)
curl -fL --retry 3 -o /tmp/amazon-ecs-init.rpm \
  "https://s3.${REGION}.amazonaws.com/amazon-ecs-agent-${REGION}/amazon-ecs-init-latest.x86_64.rpm"
dnf install -y /tmp/amazon-ecs-init.rpm
rm -f /tmp/amazon-ecs-init.rpm

# Agent settings the ECS-optimized AMI normally provides:
#  - awslogs driver: Batch jobs log to CloudWatch; without it jobs never get placed
#  - task IAM roles: the Batch job role (S3 access for Nextflow staging)
mkdir -p /etc/ecs
cat > /etc/ecs/ecs.config <<'EOF'
ECS_AVAILABLE_LOGGING_DRIVERS=["json-file","awslogs"]
ECS_ENABLE_TASK_IAM_ROLE=true
ECS_ENABLE_TASK_IAM_ROLE_NETWORK_HOST=true
ECS_LOGLEVEL=info
EOF
systemctl enable ecs

# Start the agent once so ecs-init caches the agent container image in the AMI
# (faster boots, no download needed at launch). There is no cluster/IAM role
# here, so registration is expected to fail; we only want the image.
systemctl start ecs || true
for i in $(seq 1 30); do
  docker image inspect amazon/amazon-ecs-agent:latest >/dev/null 2>&1 && break
  sleep 5
done
if docker image inspect amazon/amazon-ecs-agent:latest >/dev/null 2>&1; then
  echo "ECS agent image cached"
else
  echo "WARNING: ECS agent image not cached; it will be downloaded at boot (needs internet/NAT)"
fi
systemctl stop ecs || true
docker rm -f ecs-agent >/dev/null 2>&1 || true

# Clear agent state so each new instance registers fresh
rm -rf /var/lib/ecs/data/* /var/log/ecs/*

echo "--- Container runtime ---"
rpm -qa | grep -Ei '^(docker-ce|containerd|amazon-ecs-init)' || true
systemctl is-enabled docker ecs
cat /etc/ecs/ecs.config
getenforce 2>/dev/null || true

# Tidy up before imaging
rm -rf "$STAGE_DIR"
dnf clean all
rm -f /root/.bash_history "/home/${SUDO_USER:-rocky}/.bash_history"
REMOTE

# ------------------------------ create AMI -----------------------------------
log "Creating AMI '$AMI_NAME' (instance will reboot for a consistent image)"
IMAGE_ID=$(awsr ec2 create-image --instance-id "$INSTANCE_ID" \
  --name "$AMI_NAME" \
  --description "DRAGEN 4.6 FPGA (BYOL/BioInsight) + Docker/ECS agent on $(awsr ec2 describe-images --image-ids "$BASE_AMI_ID" --query "Images[0].Name" --output text)" \
  --tag-specifications "ResourceType=image,Tags=[{Key=Name,Value=$AMI_NAME}]" \
                       "ResourceType=snapshot,Tags=[{Key=Name,Value=$AMI_NAME}]" \
  --query ImageId --output text)
log "AMI $IMAGE_ID pending; waiting up to $IMAGE_TIMEOUT_MIN min"
deadline=$(( $(date +%s) + IMAGE_TIMEOUT_MIN*60 ))
while :; do
  state=$(awsr ec2 describe-images --image-ids "$IMAGE_ID" --query 'Images[0].State' --output text)
  case "$state" in
    available) IMAGE_DONE=true; break ;;
    failed|error|invalid) die "AMI $IMAGE_ID entered state $state" ;;
  esac
  (( $(date +%s) > deadline )) && die "Timed out waiting for AMI $IMAGE_ID (state $state)"
  sleep 30
done

if [[ "$SET_IMDS_V2" == "true" ]]; then
  log "Marking AMI as IMDSv2-only"
  awsr ec2 modify-image-attribute --image-id "$IMAGE_ID" --imds-support v2.0
fi

log "DONE. New DRAGEN AMI: $IMAGE_ID ($AMI_NAME) in $REGION"