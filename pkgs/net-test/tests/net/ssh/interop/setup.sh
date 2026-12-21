#!/bin/bash
# Runs in the container: a KDC for the realm TEST.REALM, sshd on port 22, dropbear on port 2222, and the user alice.
set -euo pipefail
cat > /etc/krb5.conf <<'E'
[libdefaults]
 default_realm = TEST.REALM
 dns_lookup_kdc = false
 dns_canonicalize_hostname = false
 rdns = false
 qualify_shortname = ""
[realms]
 TEST.REALM = {
  kdc = 127.0.0.1
 }
[domain_realm]
 .test = TEST.REALM
E
mkdir -p /etc/krb5kdc
cat > /etc/krb5kdc/kdc.conf <<'E'
[kdcdefaults]
 kdc_ports = 88
 kdc_tcp_ports = 88
[realms]
 TEST.REALM = {
  supported_enctypes = aes256-cts-hmac-sha384-192:normal aes128-cts-hmac-sha256-128:normal aes256-cts-hmac-sha1-96:normal aes128-cts-hmac-sha1-96:normal
 }
E
kdb5_util create -s -r TEST.REALM -P master > /dev/null 2>&1
kadmin.local addprinc -pw secret alice > /dev/null 2>&1
kadmin.local addprinc -pw secret mallory > /dev/null 2>&1
# a service with a key of each encryption type
for t in aes256-cts-hmac-sha384-192 aes128-cts-hmac-sha256-128 aes256-cts-hmac-sha1-96 aes128-cts-hmac-sha1-96; do
  for h in $t.test mac-$t.test; do
    kadmin.local addprinc -randkey -e $t:normal host/$h > /dev/null 2>&1
    kadmin.local ktadd -k $([[ $h = mac-* ]] && echo /root/mac.keytab || echo /etc/krb5.keytab) -e $t:normal host/$h > /dev/null 2>&1
  done
done
useradd -m -s /bin/bash alice; echo 'alice:pw-alice' | chpasswd
mkdir -p /home/alice/.ssh; cp /root/id.pub /home/alice/.ssh/authorized_keys; chown -R alice:alice /home/alice/.ssh; chmod 700 /home/alice/.ssh; chmod 600 /home/alice/.ssh/authorized_keys
krb5kdc
echo secret | kinit -c FILE:/root/cc alice > /dev/null
echo secret | kinit -c FILE:/root/cc-mallory mallory > /dev/null
ssh-keygen -A > /dev/null
printf 'GSSAPIAuthentication yes\nGSSAPIStrictAcceptorCheck no\nPasswordAuthentication no\nKbdInteractiveAuthentication no\nLogLevel VERBOSE\n' > /etc/ssh/sshd_config.d/00-test.conf
/usr/sbin/sshd -E /var/log/sshd.log
mkdir -p /etc/dropbear; dropbear -R -E -p 2222 2> /var/log/dropbear.log
chmod 644 /root/mac.keytab
echo ready
