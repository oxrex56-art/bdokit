# Monitoring install

Install scripts for Oracle Linux 8:

- `install-zabbix.sh` - Zabbix 8.0 LTS + PostgreSQL 16 + Nginx (PHP 8.2, Nginx 1.24 module streams). Quick mode (`-q`) asks nothing; choose mode (`-c`, or `-x 1,4` to name the parts to leave out) lists the optional parts: agent on the server, auto-registration, new Admin password, IP lock. Then unattended: writes the web config itself (no setup wizard), tests and fixes the DB login, creates the auto-registration actions and checks the result. On a machine with an older Zabbix (e.g. 6.4) it offers an in-place upgrade after a database backup
- `install-wazuh.sh` - Wazuh 4.14 all-in-one (use `WAZUH_IGNORE_CHECK=1` on Oracle Linux)
- `manual-zabbix-agent2-linux.md` - step-by-step Zabbix agent2 install without the script, including how to SSH from a Windows cmd into the Linux machine
- `install-agents-linux.sh` - Zabbix agent2 8.0 + Wazuh agent on Linux; adds the host to Zabbix through the API
- `Install-Agents.ps1` - Zabbix agent2 8.0 + Wazuh agent on Windows; upgrades an older agent2
- `setup-autoreg.sh` - run once on the Zabbix server so new agents register themselves
- `lock-ip.sh` - keep the current IP fixed (Linux)
- `Lock-IP.ps1` - keep the current IP fixed (Windows)
- `index.html` - step-by-step page with copy buttons (GitHub Pages), from creating the ESXi VM (Oracle Linux or Windows Server 2022) onward
- `img/` - screenshots for the VM and Oracle Linux install steps

```
sudo bash install-zabbix.sh
sudo WAZUH_IGNORE_CHECK=1 bash install-wazuh.sh
```

The agent scripts have the same two modes: quick (`-q`, `-Quick`) asks only for the server IP, looks at which ports answer there and installs the matching agents; choose (`-c`, `-Choose`) asks everything.

Every question in the scripts is preceded by a short "What to type" box explaining
what the value is and where to find it (Thai when the terminal can show it,
English on the plain VM console; force with `KIT_LANG=th|en`, or `-Thai`/`-English` on Windows).
If the Zabbix server is older than the agent, the agent scripts offer the matching agent version.
