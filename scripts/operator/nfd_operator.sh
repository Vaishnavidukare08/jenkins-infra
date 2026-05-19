#!bin/bash
echo "Creating nfd_vars.yaml"
rm -rf ~/.ansible
ansible all -m setup -a 'gather_subset=!all'

cd ${WORKSPACE}/ocp4-playbooks-extras
cp exmaples/ocp_nfd_operator_vars.yml ocp_nfd_operator_vars.yml
sed -i "s|ocp_nfd:.*$|ocp_nfd: true|g" ocp_nfd_vars.yaml
sed -i "s|update_channel:.*$|update_channel: \"${NFD_UPDATE_CHANNEL}\"|g" ocp_nfd_vars.yaml
sed -i "s|nfd_instance_image_version:.*$|nfd_instance_image_version: \"${NFD_IMAGE_VERSION}\"|g" ocp_nfd_vars.yaml
sed -i "s|nfd_catalogsource:.*$|nfd_catalogsource: \"${NFD_CATALOGSOURCE_IMAGE}\"|g" ocp_nfd_vars.yaml
cat ocp_nfd_vars.yaml
#Inventory Details
cp examples/inventory ./nfd_inventory
sed -i "s|localhost|${BASTION_IP}|g" nfd_inventory
sed -i 's/ansible_connection=local/ansible_connection=ssh/g' nfd_inventory
sed -i "s|ssh|ssh ansible_ssh_private_key_file=${WORKSPACE}/deploy/id_rsa|g" nfd_inventory
cat nfd_inventory
cat ansible.cfg
ansible-playbook -i nfd_inventory -e @ocp_nfd_vars.yaml playbooks/ocp-nfd-operator.yml > ${WORKSPACE}/deploy/nfd-e2e-output.txt 2>&1