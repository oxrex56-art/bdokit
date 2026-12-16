# Monitoring install

Install scripts for Oracle Linux 8:

- `install-zabbix.sh` - Zabbix 6.4 + PostgreSQL 16 + Nginx (asks for the DB password)
- `install-wazuh.sh` - Wazuh 4.14 all-in-one (use `WAZUH_IGNORE_CHECK=1` on Oracle Linux)
- `install-agents-linux.sh` - Zabbix agent2 + Wazuh agent on Linux
- `Install-Agents.ps1` - Zabbix agent2 + Wazuh agent on Windows
- `setup-autoreg.sh` - run once on the Zabbix server so new agents register themselves
- `lock-ip.sh` - keep the current IP fixed (Linux)
- `Lock-IP.ps1` - keep the current IP fixed (Windows)
- `index.html` - step-by-step page with copy buttons (GitHub Pages), from creating the ESXi VM (Oracle Linux or Windows Server 2022) onward
- `img/` - screenshots for the VM and Oracle Linux install steps

```
sudo bash install-zabbix.sh
sudo WAZUH_IGNORE_CHECK=1 bash install-wazuh.sh
```
