export AWS_REGION=us-east-1
AMI=ami-012b32288aea9b5c4
SUBNET=subnet-60741f3c      # any subnet you can launch into (e.g., the DRAGEN private subnet)

# 1. Launch a temporary instance that prints the libdragen path to the console at boot
IID=$(aws ec2 run-instances \
  --image-id $AMI \
  --instance-type f2.6xlarge \
  --subnet-id $SUBNET \
  --user-data '#!/bin/bash
ls -l /usr/lib64/libdragen.so* /opt/edico/bin/dragen 2>&1 | sed "s/^/DRAGENSO: /" > /dev/console
/opt/edico/bin/dragen --version 2>&1 | sed "s/^/DRAGENSO: /" > /dev/console' \
  --tag-specifications 'ResourceType=instance,Tags=[{Key=Name,Value=dragen-ami-probe}]' \
  --query 'Instances[0].InstanceId' --output text)
echo $IID

# 2. Wait for it to boot (the console log can take a few minutes to appear)
aws ec2 wait instance-status-ok --instance-ids $IID

# 3. Read the result
aws ec2 get-console-output --instance-id $IID --latest --output text | grep DRAGENSO

# 4. Terminate it (an f2.6xlarge is billed while it runs)
aws ec2 terminate-instances --instance-ids $IID