## Smoke Test Guide

Baseline and end-to-end smoke test

Create the external provider network and subnet, a raw-format test
image, a tiny flavor, a keypair and security-group rules, a tenant
network and router, then boot a VM with a floating IP and attach a
volume. Confirm objects appear in the images, VMs, and volumes pools on
Ceph. This also proves Glance and Nova work with the rotated Ceph keys,
which only Cinder has been confirmed on.

When it passes, snapshot all four VMs in VirtualBox as your known-good
baseline.

**Check the services:**

source /etc/kolla/admin-openrc.sh

openstack service list

openstack compute service list

openstack network agent list

openstack volume service list

Every service should show up or enabled, with no down entries.

**Create the networks, image and flavor:**

bash

# external network (same CIDR we planned for the Zuul work)

openstack network create \--external \--provider-network-type flat
\--provider-physical-network physnet1 provider-net

openstack subnet create \--network provider-net \--no-dhcp
\--subnet-range 203.0.113.0/24 \\

\--allocation-pool start=203.0.113.100,end=203.0.113.200 provider-subnet

\# tenant network + router

openstack network create demo-net

openstack subnet create \--network demo-net \--subnet-range
192.168.100.0/24 \--dns-nameserver 8.8.8.8 demo-subnet

openstack router create demo-router

openstack router set \--external-gateway provider-net demo-router

openstack router add subnet demo-router demo-subnet

\# raw image (Ceph can only copy-on-write clone raw images; qcow2 gets
converted on every volume create)

sudo apt install -y qemu-utils

wget
https://download.cirros-cloud.net/0.6.2/cirros-0.6.2-x86_64-disk.img

qemu-img convert -f qcow2 -O raw cirros-0.6.2-x86_64-disk.img cirros.raw

openstack image create \--file cirros.raw \--disk-format raw
\--container-format bare \--public cirros

\# small flavor (the computes only have 6 GB each), keypair, security
group rules

openstack flavor create \--vcpus 1 \--ram 512 \--disk 1 m1.tiny

ssh-keygen -t ed25519 -f \~/.ssh/lab-key -N \"\"

openstack keypair create \--public-key \~/.ssh/lab-key.pub lab-key

openstack security group rule create \--proto icmp default

openstack security group rule create \--proto tcp \--dst-port 22 default



**Boot a VM and give it a volume:**

bash

openstack server create \--flavor m1.tiny \--image cirros \--network
demo-net \--key-name lab-key vm1

openstack floating ip create provider-net

openstack server add floating ip vm1 \<the-floating-ip\>

openstack server add volume vm1 test-vol

openstack server list

**Confirm the data landed in Ceph** (on ceph-mon-01, in a cephadm
shell):

bash

rbd ls -p images \# the cirros image UUID

rbd ls -p vms \# \<instance-uuid\>\_disk

rbd ls -p volumes \# volume-\<uuid\>

Seeing an object in all three pools proves Glance, Nova and Cinder each
connect to Ceph with their own key.

**Reaching the floating IP:** nothing outside the OpenStack nodes can
reach 203.0.113.0/24 yet, and the provider NICs have no IP. For a quick
test from ctrl-node-01, put an address on the external bridge. This
assumes Kolla named it br-ex, so check with ip a show br-ex first:

bash

sudo ip addr add 203.0.113.250/24 dev br-ex

ping -c3 \<the-floating-ip\>

ssh -i \~/.ssh/lab-key cirros@\<the-floating-ip\>

That IP disappears on reboot, which is fine for a test. When VM,
floating IP and volume all work, snapshot the four VMs from the Windows
host so you have a known-good baseline to roll back to:

powershell

foreach (\$vm in
\"ctrl-node-01\",\"comp-node-01\",\"comp-node-02\",\"ceph-mon-01\") {

VBoxManage snapshot \$vm take \"day2-baseline\" \--live

}


