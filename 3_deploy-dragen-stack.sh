#!/usr/bin/env bash
#
# deploy-dragen-stack.sh — create a DRAGEN AWS Batch CloudFormation stack from this repo.
#
# Queries your AWS account and lets you pick the VPC, subnets and key pair interactively,
# checks prerequisites (AMI access, buckets, template validity), uploads this repo to the
# Quick Start bucket, creates the stack (rollback disabled, so failures can be inspected),
# waits for it, and prints the Batch queue / job definition names or the first failure.
#
# Usage:
#   ./deploy-dragen-stack.sh [options]
#
# Options (anything not given is prompted for):
#   -n NAME     Stack name (default: dragen-<DRAGEN version from batch.template.yaml>)
#   -v VPC_ID   VPC ID
#   -a SUBNET   Private subnet 1 ID
#   -b SUBNET   Private subnet 2 ID
#   -k KEYPAIR  EC2 key pair name
#   -t TYPE     Instance type: f2.6xlarge (default) or f2.12xlarge
#   -r REGION   AWS region (default: us-east-1)
#   -q BUCKET   Quick Start bucket (default: dhslab-dragen-quickstart)
#   -p PREFIX   Quick Start key prefix (default: dragen-aws-batch-quickstart/)
#   -g BUCKET   Genomics data bucket (default: dhslab-dragen-data)
#   -U          Skip uploading the repo to S3 (use what is already there)
#   -W          Don't wait for the stack to finish
#   -y          Don't ask for final confirmation
#   -C          If creation fails, clean up automatically (don't ask)
#   -D STACK    Don't create anything: delete STACK (name or ARN) and its leftovers, then exit
#   -h          Help
#
# Cleanup (on failure, or with -D) deletes the stack and its nested stacks, empties and deletes
# the retained artifact S3 bucket, and force-deletes the ECR repository. IAM roles cannot be
# deleted under the WashU_IT_Deny_IAM_Specific policy, so they are retained and listed for IT.
# CodeBuild/Lambda CloudWatch log groups are kept for troubleshooting.
#
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TEMPLATES="$REPO_DIR/templates"

REGION=us-east-1
QS_BUCKET=dhslab-dragen-quickstart
QS_PREFIX=dragen-aws-batch-quickstart/
DATA_BUCKET=dhslab-dragen-data
INSTANCE_TYPE=f2.6xlarge
STACK_NAME="" VPC_ID="" SUBNET1="" SUBNET2="" KEYPAIR=""
UPLOAD=1 WAIT=1 ASSUME_YES=0 AUTO_CLEANUP=0 DELETE_STACK=""

usage() { sed -n '3,35p' "$0" | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }

while getopts "n:v:a:b:k:t:r:q:p:g:UWyCD:h" opt; do
  case $opt in
    n) STACK_NAME=$OPTARG ;; v) VPC_ID=$OPTARG ;; a) SUBNET1=$OPTARG ;; b) SUBNET2=$OPTARG ;;
    k) KEYPAIR=$OPTARG ;; t) INSTANCE_TYPE=$OPTARG ;; r) REGION=$OPTARG ;; q) QS_BUCKET=$OPTARG ;;
    p) QS_PREFIX=$OPTARG ;; g) DATA_BUCKET=$OPTARG ;; U) UPLOAD=0 ;; W) WAIT=0 ;; y) ASSUME_YES=1 ;;
    C) AUTO_CLEANUP=1 ;; D) DELETE_STACK=$OPTARG ;;
    h) usage 0 ;; *) usage 1 ;;
  esac
done
[[ $QS_PREFIX == */ ]] || QS_PREFIX="$QS_PREFIX/"
export AWS_DEFAULT_REGION=$REGION
AWS=(aws --region "$REGION")

# ---------- helpers ----------
bold() { printf '\033[1m%s\033[0m\n' "$*"; }
info() { printf '  %s\n' "$*"; }
warn() { printf '\033[33mWARNING:\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[31mERROR:\033[0m %s\n' "$*" >&2; exit 1; }

# choose VAR "prompt" line1 line2 ...   (first whitespace-separated field of the chosen line is the value)
choose() {
  local __var=$1 prompt=$2; shift 2
  local lines=("$@") n i reply
  n=${#lines[@]}
  (( n > 0 )) || die "Nothing to choose from for: $prompt"
  echo
  bold "$prompt"
  for i in "${!lines[@]}"; do printf '  %2d) %s\n' $((i + 1)) "${lines[$i]}"; done
  while true; do
    read -r -p "Select 1-$n: " reply </dev/tty
    if [[ $reply =~ ^[0-9]+$ ]] && (( reply >= 1 && reply <= n )); then
      printf -v "$__var" '%s' "$(awk '{print $1}' <<<"${lines[$((reply - 1))]}")"
      return
    fi
  done
}

confirm() { (( ASSUME_YES )) && return 0; ask "$1"; }
ask()     { local r; read -r -p "$1 [y/N] " r </dev/tty; [[ $r =~ ^[Yy] ]]; }

# ---------- cleanup ----------
stack_status() {
  "${AWS[@]}" cloudformation describe-stacks --stack-name "$1" --query 'Stacks[0].StackStatus' --output text 2>/dev/null || echo GONE
}

# Delete a stack; if it ends in DELETE_FAILED, retry retaining whatever failed (IAM roles, etc.)
delete_stack_retaining() {
  local s=$1 st failed
  st=$(stack_status "$s")
  [[ $st == DELETE_COMPLETE || $st == GONE ]] && return 0
  if [[ $st == DELETE_FAILED ]]; then
    failed=$("${AWS[@]}" cloudformation list-stack-resources --stack-name "$s" --output text \
      --query "StackResourceSummaries[?ResourceStatus=='DELETE_FAILED'].LogicalResourceId")
    info "Deleting $(basename "${s%/*}") retaining: ${failed:-none}"
    # shellcheck disable=SC2086
    "${AWS[@]}" cloudformation delete-stack --stack-name "$s" ${failed:+--retain-resources $failed}
  else
    info "Deleting $(basename "${s%/*}") ($st)"
    "${AWS[@]}" cloudformation delete-stack --stack-name "$s"
  fi
  "${AWS[@]}" cloudformation wait stack-delete-complete --stack-name "$s" 2>/dev/null
}

empty_and_delete_bucket() {
  local b=$1 objs
  info "Emptying versioned bucket s3://$b ..."
  while true; do
    objs=$("${AWS[@]}" s3api list-object-versions --bucket "$b" --max-items 1000 --output json \
      --query '{Objects: [Versions[].{Key:Key,VersionId:VersionId}, DeleteMarkers[].{Key:Key,VersionId:VersionId}][], Quiet: `true`}')
    [[ $objs == *'"Key"'* ]] || break
    "${AWS[@]}" s3api delete-objects --bucket "$b" --delete "$objs" >/dev/null
  done
  "${AWS[@]}" s3api delete-bucket --bucket "$b" && info "Deleted bucket s3://$b"
}

cleanup_stack() {
  local parent stacks res type id s i leftovers=()
  parent=$("${AWS[@]}" cloudformation describe-stacks --stack-name "$1" --query 'Stacks[0].StackId' --output text) \
    || die "Stack $1 not found"
  bold "Cleaning up $parent"
  # Record nested stacks and the resources that a stack delete leaves behind, before deleting anything
  stacks=$("${AWS[@]}" cloudformation list-stack-resources --stack-name "$parent" --output text \
    --query "StackResourceSummaries[?ResourceType=='AWS::CloudFormation::Stack' && PhysicalResourceId!=null].PhysicalResourceId")
  res=""
  for s in "$parent" $stacks; do
    res+=$("${AWS[@]}" cloudformation list-stack-resources --stack-name "$s" --output text \
      --query "StackResourceSummaries[?contains(['AWS::S3::Bucket','AWS::ECR::Repository','AWS::IAM::Role','AWS::IAM::InstanceProfile'],ResourceType) && PhysicalResourceId!=null].[ResourceType,PhysicalResourceId]" 2>/dev/null || true)$'\n'
  done

  for i in 1 2 3; do
    for s in $stacks; do delete_stack_retaining "$s" || true; done
    delete_stack_retaining "$parent" || true
    [[ $(stack_status "$parent") == DELETE_COMPLETE ]] && break
  done
  [[ $(stack_status "$parent") == DELETE_COMPLETE ]] && info "Stack deleted" \
    || warn "Stack still $(stack_status "$parent"); check the CloudFormation console"

  while IFS=$'\t' read -r type id; do
    [[ -n $id ]] || continue
    case $type in
      AWS::S3::Bucket)
        "${AWS[@]}" s3api head-bucket --bucket "$id" 2>/dev/null && { empty_and_delete_bucket "$id" || leftovers+=("S3 bucket $id"); } ;;
      AWS::ECR::Repository)
        "${AWS[@]}" ecr describe-repositories --repository-names "$id" >/dev/null 2>&1 &&
          { "${AWS[@]}" ecr delete-repository --repository-name "$id" --force >/dev/null && info "Deleted ECR repo $id" || leftovers+=("ECR repo $id"); } ;;
      AWS::IAM::Role)
        "${AWS[@]}" iam get-role --role-name "$id" >/dev/null 2>&1 && leftovers+=("IAM role $id") ;;
      AWS::IAM::InstanceProfile)
        "${AWS[@]}" iam get-instance-profile --instance-profile-name "$id" >/dev/null 2>&1 && leftovers+=("IAM instance profile $id") ;;
    esac
  done <<<"$res"

  if (( ${#leftovers[@]} )); then
    echo; bold "Left behind (IAM deletion is blocked by WashU policy — ask WashU IT to remove, or ignore):"
    printf '  %s\n' "${leftovers[@]}"
  fi
}

# ---------- 0. prerequisites ----------
command -v aws >/dev/null || die "aws CLI not found"
[[ -f $TEMPLATES/dragen.template.yaml ]] || die "Can't find $TEMPLATES/dragen.template.yaml"

bold "Checking AWS identity..."
IDENTITY=$("${AWS[@]}" sts get-caller-identity --query '[Account,Arn]' --output text) \
  || die "AWS credentials not working (try: aws sso login / check AWS_PROFILE)"
info "Account/ARN: $IDENTITY   Region: $REGION"

if [[ -n $DELETE_STACK ]]; then
  confirm "Delete stack $DELETE_STACK and its S3 artifact bucket / ECR repo?" || die "Aborted"
  cleanup_stack "$DELETE_STACK"
  exit 0
fi

DRAGEN_VERSION=$(grep -A2 '^  DragenVersion:' "$TEMPLATES/batch.template.yaml" | sed -n 's/.*Default: *"\{0,1\}\(v[0-9-]*\)"\{0,1\}.*/\1/p')
LIBSO=$(grep -A2 '^  LibDragenSO:' "$TEMPLATES/batch.template.yaml" | sed -n 's/.*Default: *"\{0,1\}\([^"]*\)"\{0,1\}.*/\1/p')
AMI=$(awk -v r="$REGION" '$1==r":"{f=1;next} f&&/DRAGEN:/{print $2;exit}' "$TEMPLATES/dragen.template.yaml")
[[ -n $AMI ]] || die "Region $REGION not in AWSAMIRegionMap of dragen.template.yaml"
info "DRAGEN version: ${DRAGEN_VERSION:-?}   libdragen: ${LIBSO:-?}   AMI: $AMI"

# ---------- 1. stack name ----------
[[ -n $STACK_NAME ]] || {
  def="dragen-${DRAGEN_VERSION#v}"
  read -r -p "Stack name [$def]: " STACK_NAME </dev/tty
  STACK_NAME=${STACK_NAME:-$def}
}
if st=$("${AWS[@]}" cloudformation describe-stacks --stack-name "$STACK_NAME" --query 'Stacks[0].StackStatus' --output text 2>/dev/null); then
  die "Stack '$STACK_NAME' already exists (status $st). Pick another name with -n, or delete it first."
fi

# Show what existing DRAGEN stacks use, as a hint
EXISTING=$("${AWS[@]}" cloudformation describe-stacks --output text \
  --query "Stacks[?ParentId==null && Parameters[?ParameterKey=='PrivateSubnet1ID']].[StackName,StackStatus,Parameters[?ParameterKey=='VPCID']|[0].ParameterValue,Parameters[?ParameterKey=='PrivateSubnet1ID']|[0].ParameterValue,Parameters[?ParameterKey=='PrivateSubnet2ID']|[0].ParameterValue,Parameters[?ParameterKey=='KeyPairName']|[0].ParameterValue]" 2>/dev/null || true)
if [[ -n $EXISTING ]]; then
  echo; bold "Existing DRAGEN stacks (for reference):"
  printf '  %-28s %-22s %-22s %-25s %-25s %s\n' STACK STATUS VPC SUBNET1 SUBNET2 KEYPAIR
  while read -r l; do printf '  %-28s %-22s %-22s %-25s %-25s %s\n' $l; done <<<"$EXISTING"
fi

# ---------- 2. VPC ----------
if [[ -z $VPC_ID ]]; then
  mapfile -t L < <("${AWS[@]}" ec2 describe-vpcs --output text \
    --query 'Vpcs[].[VpcId,CidrBlock,IsDefault,Tags[?Key==`Name`]|[0].Value]' |
    awk -F'\t' '{printf "%-22s %-18s %s %s\n",$1,$2,($3=="True"?"(default)":""),($4=="None"?"":$4)}')
  choose VPC_ID "Choose a VPC:" "${L[@]}"
fi

# ---------- 3. subnets ----------
F2_AZS=$("${AWS[@]}" ec2 describe-instance-type-offerings --location-type availability-zone \
  --filters Name=instance-type,Values="$INSTANCE_TYPE" --query 'InstanceTypeOfferings[].Location' --output text)
MAIN_RTB=$("${AWS[@]}" ec2 describe-route-tables --filters Name=vpc-id,Values="$VPC_ID" Name=association.main,Values=true \
  --query 'RouteTables[0].RouteTableId' --output text)

subnet_kind() {  # private/public based on whether its route table routes to an internet gateway
  local sn=$1 rtb
  rtb=$("${AWS[@]}" ec2 describe-route-tables --filters Name=association.subnet-id,Values="$sn" \
    --query 'RouteTables[0].RouteTableId' --output text)
  [[ $rtb == None || -z $rtb ]] && rtb=$MAIN_RTB
  if "${AWS[@]}" ec2 describe-route-tables --route-table-ids "$rtb" \
      --query 'RouteTables[0].Routes[].GatewayId' --output text | grep -q 'igw-'; then echo public; else echo private; fi
}

if [[ -z $SUBNET1 || -z $SUBNET2 ]]; then
  echo; info "Looking up subnets in $VPC_ID (and which AZs offer $INSTANCE_TYPE)..."
  mapfile -t RAW < <("${AWS[@]}" ec2 describe-subnets --filters Name=vpc-id,Values="$VPC_ID" --output text \
    --query 'Subnets[].[SubnetId,AvailabilityZone,CidrBlock,AvailableIpAddressCount,Tags[?Key==`Name`]|[0].Value]')
  (( ${#RAW[@]} >= 2 )) || die "VPC $VPC_ID has fewer than 2 subnets"
  SN=()
  for r in "${RAW[@]}"; do
    IFS=$'\t' read -r id az cidr ips name <<<"$r"
    kind=$(subnet_kind "$id")
    f2="no-$INSTANCE_TYPE"; grep -qw "$az" <<<"$F2_AZS" && f2="$INSTANCE_TYPE-ok"
    SN+=("$(printf '%-25s %-11s %-7s %-14s %-18s %5s IPs  %s' "$id" "$az" "$kind" "$f2" "$cidr" "$ips" "${name/None/}")")
  done
  info "Pick two PRIVATE subnets, ideally in different AZs that offer $INSTANCE_TYPE."
  [[ -n $SUBNET1 ]] || choose SUBNET1 "Choose Private Subnet 1:" "${SN[@]}"
  if [[ -z $SUBNET2 ]]; then
    REST=(); for s in "${SN[@]}"; do [[ $s == "$SUBNET1"* ]] || REST+=("$s"); done
    choose SUBNET2 "Choose Private Subnet 2:" "${REST[@]}"
  fi
fi
[[ $SUBNET1 != "$SUBNET2" ]] || die "The two subnets must be different"
for sn in "$SUBNET1" "$SUBNET2"; do
  [[ $(subnet_kind "$sn") == private ]] || warn "$sn looks PUBLIC (routes to an internet gateway); DRAGEN expects private subnets"
  az=$("${AWS[@]}" ec2 describe-subnets --subnet-ids "$sn" --query 'Subnets[0].AvailabilityZone' --output text)
  grep -qw "$az" <<<"$F2_AZS" || warn "$sn is in $az, which does not offer $INSTANCE_TYPE"
done

# ---------- 4. key pair ----------
if [[ -z $KEYPAIR ]]; then
  mapfile -t L < <("${AWS[@]}" ec2 describe-key-pairs --query 'KeyPairs[].[KeyName,KeyType]' --output text |
    awk -F'\t' '{printf "%-35s %s\n",$1,$2}')
  choose KEYPAIR "Choose an EC2 key pair:" "${L[@]}"
fi

# ---------- 5. checks ----------
echo; bold "Running checks..."
if img=$("${AWS[@]}" ec2 describe-images --image-ids "$AMI" --query 'Images[0].[Name,State]' --output text 2>/dev/null) && [[ $img != None* ]]; then
  info "AMI $AMI visible: $img"
else
  die "AMI $AMI is not visible to this account in $REGION (ask Illumina to share it / check region)"
fi
"${AWS[@]}" s3api head-bucket --bucket "$QS_BUCKET" 2>/dev/null || die "Quick Start bucket s3://$QS_BUCKET not found/accessible"
info "Quick Start bucket s3://$QS_BUCKET OK"
"${AWS[@]}" s3api head-bucket --bucket "$DATA_BUCKET" 2>/dev/null || die "Genomics bucket s3://$DATA_BUCKET not found/accessible"
info "Genomics bucket s3://$DATA_BUCKET OK"
for n in "dragen-queue_$DRAGEN_VERSION"; do
  q=$("${AWS[@]}" batch describe-job-queues --job-queues "$n" --query 'jobQueues[0].status' --output text 2>/dev/null || true)
  [[ -z $q || $q == None || $q == DELETED ]] || die "Job queue $n already exists ($q) — another stack already deployed $DRAGEN_VERSION"
done
for n in "dragen_$DRAGEN_VERSION" "dragen-spot_$DRAGEN_VERSION"; do
  c=$("${AWS[@]}" batch describe-compute-environments --compute-environments "$n" --query 'computeEnvironments[0].status' --output text 2>/dev/null || true)
  [[ -z $c || $c == None ]] || die "Compute environment $n already exists ($c) — another stack already deployed $DRAGEN_VERSION"
done
info "No existing Batch resources named *_$DRAGEN_VERSION"

TEMPLATE_URL="https://${QS_BUCKET}.s3.${REGION}.amazonaws.com/${QS_PREFIX}templates/dragen.template.yaml"

# ---------- 6. summary ----------
echo; bold "About to deploy:"
cat <<EOF
  Stack name      : $STACK_NAME
  Region          : $REGION
  Template        : $TEMPLATE_URL
  Upload repo     : $([[ $UPLOAD == 1 ]] && echo "yes -> s3://$QS_BUCKET/$QS_PREFIX (branch: $(git -C "$REPO_DIR" branch --show-current 2>/dev/null || echo ?))" || echo no)
  VPC             : $VPC_ID
  Subnets         : $SUBNET1, $SUBNET2
  Key pair        : $KEYPAIR
  Instance type   : $INSTANCE_TYPE
  Genomics bucket : $DATA_BUCKET
  DRAGEN          : $DRAGEN_VERSION  ($AMI, $LIBSO)
  Creates         : dragen-queue_$DRAGEN_VERSION, dragen_$DRAGEN_VERSION, dragen-spot_$DRAGEN_VERSION
  On failure      : rollback DISABLED (resources kept for inspection)
EOF
if [[ -n $(git -C "$REPO_DIR" status --porcelain -- templates app 2>/dev/null) ]]; then
  warn "templates/ or app/ have uncommitted changes; they will be uploaded as-is"
fi
confirm "Proceed?" || die "Aborted"

# ---------- 7. upload + validate ----------
if (( UPLOAD )); then
  echo; bold "Uploading repo to s3://$QS_BUCKET/$QS_PREFIX ..."
  "${AWS[@]}" s3 sync "$REPO_DIR" "s3://$QS_BUCKET/$QS_PREFIX" --only-show-errors \
    --exclude ".git/*" --exclude "*.dir_bash_history" --exclude "*.sarif" --exclude "*.log" --exclude "submodules/*"
  info "done"
fi
bold "Validating template..."
"${AWS[@]}" cloudformation validate-template --template-url "$TEMPLATE_URL" >/dev/null || die "Template validation failed"
info "OK"

# ---------- 8. create ----------
echo; bold "Creating stack $STACK_NAME ..."
STACK_ID=$("${AWS[@]}" cloudformation create-stack \
  --stack-name "$STACK_NAME" \
  --template-url "$TEMPLATE_URL" \
  --on-failure DO_NOTHING \
  --capabilities CAPABILITY_IAM CAPABILITY_NAMED_IAM CAPABILITY_AUTO_EXPAND \
  --parameters \
    ParameterKey=VPCID,ParameterValue="$VPC_ID" \
    ParameterKey=PrivateSubnet1ID,ParameterValue="$SUBNET1" \
    ParameterKey=PrivateSubnet2ID,ParameterValue="$SUBNET2" \
    ParameterKey=KeyPairName,ParameterValue="$KEYPAIR" \
    ParameterKey=InstanceType,ParameterValue="$INSTANCE_TYPE" \
    ParameterKey=GenomicsS3Bucket,ParameterValue="$DATA_BUCKET" \
    ParameterKey=QSS3BucketName,ParameterValue="$QS_BUCKET" \
    ParameterKey=QSS3BucketRegion,ParameterValue="$REGION" \
    ParameterKey=QSS3KeyPrefix,ParameterValue="$QS_PREFIX" \
  --tags Key=Name,Value=Dragen Key=DragenVersion,Value="$DRAGEN_VERSION" \
  --query StackId --output text)
info "StackId: $STACK_ID"
info "Console: https://$REGION.console.aws.amazon.com/cloudformation/home?region=$REGION#/stacks/stackinfo?stackId=$STACK_ID"
(( WAIT )) || exit 0

# ---------- 9. wait ----------
show_failures() {
  local s
  for s in "$STACK_ID" $("${AWS[@]}" cloudformation list-stack-resources --stack-name "$STACK_ID" \
      --query "StackResourceSummaries[?ResourceType=='AWS::CloudFormation::Stack'].PhysicalResourceId" --output text); do
    "${AWS[@]}" cloudformation describe-stack-events --stack-name "$s" --output text \
      --query 'reverse(StackEvents)[?ends_with(ResourceStatus,`FAILED`)].[Timestamp,LogicalResourceId,ResourceStatusReason]' |
      sed "s|^|  [$(basename "${s%/*}")] |" | head -3
  done
}

echo; bold "Waiting for stack (container build alone can take 20-40 min; Ctrl-C is safe, the stack keeps going)..."
last=""
while true; do
  status=$("${AWS[@]}" cloudformation describe-stacks --stack-name "$STACK_ID" --query 'Stacks[0].StackStatus' --output text)
  nested=$("${AWS[@]}" cloudformation list-stack-resources --stack-name "$STACK_ID" --output text \
    --query "StackResourceSummaries[?ResourceType=='AWS::CloudFormation::Stack' || ResourceType=='AWS::CloudFormation::WaitCondition'].[LogicalResourceId,ResourceStatus]" | tr '\t\n' ': ')
  line="$status | $nested"
  [[ $line != "$last" ]] && printf '  %s  %s\n' "$(date +%H:%M:%S)" "$line" && last=$line
  case $status in
    CREATE_COMPLETE) break ;;
    *FAILED|*ROLLBACK*) echo; bold "Stack failed. First failures (oldest first):"; show_failures
      cat <<EOF

  If WaitConditionContainerBuild timed out, read the CodeBuild log (kept after cleanup):
    aws logs describe-log-groups --log-group-name-prefix /aws/codebuild/$STACK_NAME --query 'logGroups[].logGroupName'
  To clean up later:  $0 -D $STACK_NAME
EOF
      echo
      if (( AUTO_CLEANUP )) || ask "Delete the failed stack and its leftovers now?"; then
        cleanup_stack "$STACK_ID"
      else
        info "Left in place for inspection."
      fi
      exit 1 ;;
  esac
  sleep 30
done

# ---------- 10. outputs ----------
BATCH_STACK=$("${AWS[@]}" cloudformation describe-stack-resource --stack-name "$STACK_ID" --logical-resource-id Batch \
  --query 'StackResourceDetail.PhysicalResourceId' --output text)
echo; bold "Stack $STACK_NAME created. Batch resources:"
"${AWS[@]}" cloudformation describe-stacks --stack-name "$BATCH_STACK" --query 'Stacks[0].Outputs[].[OutputKey,OutputValue]' --output table
cat <<EOF

Nextflow:
  queue     = 'dragen-queue_$DRAGEN_VERSION'
  container = 'job-definition://dragen_$DRAGEN_VERSION:1'
EOF
