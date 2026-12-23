#!/bin/bash

export HUB_ADMIN_USER="tanzu_platform_admin"
export HUB_HOSTNAME="hub.${ENV_NAME}.cf-app.com"
export HUB_REGION="tanzu-academy"

# Source library files after ALL variables are defined
source $CONFIG_DIR/${PRODUCT_SLUG}/${PRODUCT_VERSION}/scripts/lib/common.sh

om() { command om -k "$@"; }

# Extract the AZ list from the director config and then construct
# different formats of that information for use in interpolation
# variables.
#
# First, extract AZ names into an array ...
azs=($(om staged-director-config | om interpolate --path '/az-configuration' | awk '/^ *name:/ { print $2; }'))

# Reformat into different forms ...
az_list="[$(echo ${azs[*]} | sed -e 's/ /, /g')]"     # [z1, z2, z3]
single_az=${azs[0]}                                   # z1
az_name_list=$(printf "{name: %s}, " ${azs[*]})       # Intermediate: {name: z2}, {name: z2}, {name: z3},
az_name_list="[${az_name_list%, }]"                   # Final: [{name: z2}, {name: z2}, {name: z3}]

# Now other variables we need for the config
environment_tag=${OM_HOSTNAME#pcf.}
environment_tag=${environment_tag%%.*}

# Perform configuration so we can access the Hub K8S cluster

om bosh-env > bosh_env.sh
export BOSH_ALL_PROXY="ssh+socks5://ubuntu@${OM_HOSTNAME}:8022?private-key=$(pwd)/opsman.key"
source bosh_env.sh
bosh instances --json > instances.json

    INSTANCES=$(bosh instances --json)
    K8S_MASTER_IP=$(echo ${INSTANCES} | jq -r '.Tables[].Rows[] | select((.instance | startswith("system/")) and (.deployment | startswith("hub-"))).ips')
    REGISTRY_INSTANCE_INFO=$(echo ${INSTANCES} | jq -r '.Tables[].Rows[] | select((.instance | startswith("registry/")) and (.deployment | startswith("hub-")))')
    REGISTRY_INSTANCE_NAME=$(echo "${REGISTRY_INSTANCE_INFO}" | jq -r '.instance')
    HUB_DEPLOYMENT_NAME=$(echo "${REGISTRY_INSTANCE_INFO}" | jq -r '.deployment')

    # Get kubeconfig using SSH instead of SCP
    echo "Fetching kubeconfig from ${REGISTRY_INSTANCE_NAME}..." >&2
    bosh -d ${HUB_DEPLOYMENT_NAME} scp ${REGISTRY_INSTANCE_NAME}:/var/vcap/jobs/hubsm-install/config/kubeconfig /tmp/

    TOKEN=$(cat /tmp/kubeconfig | yq '.users[0].user.token')

    KUBECONFIG="/tmp/config"

    cat << EOF > ${KUBECONFIG}
apiVersion: v1
kind: Config
clusters:
  - name: kubernetes
    cluster:
      insecure-skip-tls-verify: true
      server: https://localhost:8443
contexts:
  - name: context
    context:
      cluster: kubernetes
      user: admin
users:
  - name: admin
    user:
      token: ${TOKEN}
current-context: context
EOF

    # Set up SSH tunnel for kubectl
    echo "Setting up SSH tunnel for kubectl access..." >&2
    
    # Kill any existing SSH tunnels to avoid conflicts
    pkill -f "ssh.*${OM_HOSTNAME}" 2>/dev/null || true
    sleep 1
    
    # Create port forwarding tunnel: local 8443 -> K8S_MASTER_IP:8443 via OM_HOSTNAME
    echo "Creating SSH tunnel: localhost:8443 -> ${K8S_MASTER_IP}:8443 via ${OM_HOSTNAME}" >&2
    ssh -L 8443:${K8S_MASTER_IP}:8443 -N -f -o StrictHostKeyChecking=no -i opsman.key ubuntu@${OM_HOSTNAME} -p 8022
    
    # Wait for tunnel to establish
    sleep 2
    
    # Test tunnel connectivity
    if ! nc -z localhost 8443 2>/dev/null; then
        echo "Warning: SSH tunnel may not be established yet" >&2
    else
        echo "SSH tunnel established successfully" >&2
    fi

export KUBECONFIG=${KUBECONFIG}

echo "Setting Hub admin user password to non expiring..."

# The postgres pod name is dynamic (e.g. postgresql-0, postgres-<random>-0), so discover it
POSTGRES_POD=$(kubectl -n tanzusm get pods -o name | sed 's|^pod/||' | grep -E '^postgres.*-0$' | head -n 1)
if [ -z "${POSTGRES_POD}" ]; then
    echo "Error: could not find a postgres pod in namespace tanzusm" >&2
    exit 1
fi
echo "Using postgres pod: ${POSTGRES_POD}"

kubectl -n tanzusm exec "${POSTGRES_POD}" -c pg-container -- \
    psql -d uaa -c "update users set passwd_change_required = false where username = '${HUB_ADMIN_USER}'"

# Make Tanzu Hub embeddable in a cross-site iframe (Educates workshops)
HUB_FQDN="${HUB_HOSTNAME}" $CONFIG_DIR/${PRODUCT_SLUG}/${PRODUCT_VERSION}/scripts/lib/iframe-embed-overlays.sh

# Set credentials required for the Tanzu Hub CLI
export HUB_TARGET=${HUB_HOSTNAME}
export HUB_USERNAME=${HUB_ADMIN_USER}
export HUB_PASSWORD=$(om credentials --product-name hub --credential-reference .properties.admin_password --credential-field secret)

# Add the Tanzu Hub license
th -k license add --key ${HUB_LICENSE_KEY}

echo "Script completed successfully!" >&2
