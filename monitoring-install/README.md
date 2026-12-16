# Monitoring install

Install scripts for Oracle Linux 8:

- `install-zabbix.sh` - Zabbix 6.4 + PostgreSQL 16 + Nginx (asks for the DB password)
- `install-wazuh.sh` - Wazuh 4.14 all-in-one (use `WAZUH_IGNORE_CHECK=1` on Oracle Linux)
- `index.html` - step-by-step page with copy buttons (GitHub Pages)

```
sudo bash install-zabbix.sh
sudo WAZUH_IGNORE_CHECK=1 bash install-wazuh.sh
```
