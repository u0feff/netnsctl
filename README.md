# Example

Config `/etc/netnsctl/ns0.conf`

```
SUBNET=10.200.1.0/24
SUBNET_IP6=fd00:200:1::/112
WAN_IF=enp4s0.30
```

Binding another service:

```
[Unit]
...
After=netns@ns0.service
Wants=netns@ns0.service

[Service]
...
NetworkNamespacePath=/var/run/netns/ns0
```
