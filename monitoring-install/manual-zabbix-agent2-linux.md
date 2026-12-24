# ติดตั้ง Zabbix agent2 บน Linux ทีละคำสั่ง (ไม่ใช้สคริปต์)

ใช้กับ Oracle Linux / RHEL / Rocky / Alma 8 ถ้าอยากได้แบบคำสั่งเดียวจบ ให้ใช้ `install-agents-linux.sh`
(หน้าเว็บ: https://oxrex56-art.github.io/bdokit/monitoring-install/#agent-linux) สคริปต์นั้นทำทุกขั้นข้างล่างให้
และเพิ่มเครื่องเข้า Zabbix ให้เองด้วย

ข้อควรรู้ก่อนเริ่ม
- เลขเวอร์ชัน agent ต้อง **ไม่ใหม่กว่า** Zabbix server ดูเวอร์ชัน server ได้ที่ท้ายหน้าเว็บ Zabbix
  ตัวอย่างนี้ใช้ `VER=8.0` ถ้า server ของคุณเป็น 7.4 ให้แก้เป็น `VER=7.4`
- ทุกคำสั่งที่มี `sudo` ต้องใช้ผู้ใช้ที่อยู่ในกลุ่ม sudo ถ้าขึ้น `is not in the sudoers file`
  ให้พิมพ์ `su -` ใส่รหัส root แล้วรันคำสั่งโดยตัดคำว่า `sudo` ออก

## 0. เข้าเครื่อง Linux จาก cmd ของ Windows ด้วย SSH (ทางเลือก)

ทำให้พิมพ์และวางคำสั่งจากเครื่อง Windows ได้ ไม่ต้องนั่งพิมพ์ที่หน้าจอ VM

1. ที่เครื่อง Windows เปิด `cmd` ธรรมดา (ไม่ต้อง administrator)
2. พิมพ์ `ssh ชื่อผู้ใช้@IP` เช่น

   ```
   ssh hr@10.10.10.150
   ```

   - **ชื่อผู้ใช้** คือชื่อที่ใช้ล็อกอินเครื่อง Linux (ไม่ใช่ชื่อผู้ใช้ Windows)
   - **IP** คือ IP ของเครื่อง Linux ดูที่หน้าจอเครื่องนั้นด้วย `hostname -I`
3. ครั้งแรกจะถาม `Are you sure you want to continue connecting (yes/no/[fingerprint])?` พิมพ์ `yes` เต็มคำ
4. ใส่รหัสผ่านของผู้ใช้ Linux นั้น (ตอนพิมพ์จะไม่เห็นตัวอักษร เป็นเรื่องปกติ)
5. เข้าสำเร็จเมื่อพรอมต์เปลี่ยนเป็น `[hr@localhost ~]$` จากนี้พิมพ์หรือวาง (คลิกขวาในหน้าต่าง cmd) คำสั่งในขั้นถัดไปได้เลย
6. เลิกใช้ พิมพ์ `exit`

แก้ปัญหาที่พบบ่อย

| อาการ | วิธีแก้ |
|---|---|
| `'ssh' is not recognized` | ที่ PowerShell แบบ administrator: `Add-WindowsCapability -Online -Name OpenSSH.Client~~~~0.0.1.0` |
| `Connection refused` หรือ `timed out` | ที่หน้าจอเครื่อง Linux: `sudo systemctl enable --now sshd` แล้ว `sudo firewall-cmd --permanent --add-service=ssh` และ `sudo firewall-cmd --reload` |
| `REMOTE HOST IDENTIFICATION HAS CHANGED` | สร้างเครื่องใหม่แต่ใช้ IP เดิม ที่ Windows พิมพ์ `ssh-keygen -R 10.10.10.150` (ใส่ IP ของคุณ) แล้วต่อใหม่ |
| `Permission denied` | ชื่อผู้ใช้หรือรหัสผ่านไม่ถูก ลองเข้าที่หน้าจอ VM ด้วยชื่อและรหัสเดียวกันก่อน |

อย่าต่อคำสั่งติดตั้งท้าย `ssh` ในบรรทัดเดียว (`ssh hr@IP "คำสั่ง"`) เพราะคำถามของสคริปต์จะไม่ขึ้น
ให้เข้าไปก่อนแล้วค่อยพิมพ์คำสั่งในหน้าต่างนั้น

## 1. ติดตั้ง repository ของ Zabbix และ zabbix-agent2

```
VER=8.0
```
```
sudo rpm -Uvh https://repo.zabbix.com/zabbix/$VER/release/oracle/8/noarch/zabbix-release-latest-$VER.el8.noarch.rpm
```
```
sudo dnf clean all
```
```
sudo dnf install zabbix-agent2 -y
```
```
zabbix_agent2 -V
```

ถ้าไม่ใช่ Oracle Linux ให้แก้คำว่า `oracle` ในลิงก์เป็น `rhel`, `rocky` หรือ `alma` ตามระบบ

## 2. เปิดบริการและ firewall

```
sudo systemctl enable --now zabbix-agent2
```
```
sudo systemctl status zabbix-agent2
```
```
sudo firewall-cmd --permanent --add-port=10050/tcp
```
```
sudo firewall-cmd --reload
```

พอร์ต 10050 คือพอร์ตของ agent ที่ server เข้ามาเก็บข้อมูล ส่วน 10051 เป็นพอร์ตของ server เอง
เครื่อง agent ไม่ต้องเปิดพอร์ตนี้

## 3. แก้ไฟล์ตั้งค่าและรีสตาร์ต

```
sudo nano /etc/zabbix/zabbix_agent2.conf
```

แก้ 3 บรรทัดนี้ (ค้นหาด้วย Ctrl+W บันทึกด้วย Ctrl+O แล้ว Enter ออกด้วย Ctrl+X)

```
Server=IP ของ Zabbix server
ServerActive=IP ของ Zabbix server
Hostname=ชื่อที่ตั้งตอนสร้าง host ในหน้าเว็บ Zabbix (สะกดให้ตรงทุกตัว)
```

- ใส่เป็นเลข IP ของเครื่องที่ลง Zabbix server ห้ามใส่ชื่อเว็บหรือ `127.0.0.1`
  (127.0.0.1 ใช้ได้เฉพาะ agent ที่อยู่เครื่องเดียวกับ server)
- ถ้าอยากให้ server เพิ่ม host เอง ให้เติมอีกบรรทัด `HostMetadata=Linux`
  (ต้องมีกฎ auto-registration ที่ server ซึ่ง `install-zabbix.sh` สร้างไว้ให้แล้ว)

```
sudo systemctl restart zabbix-agent2
```
```
sudo systemctl status zabbix-agent2
```

## 4. ทดสอบดึงค่าจากเครื่อง Zabbix server

พิมพ์บนเครื่อง **Zabbix server** (ไม่ใช่เครื่อง agent) แก้ IP เป็นของเครื่อง agent

```
zabbix_get -s IP_เครื่อง_agent -p 10050 -k agent.version
```

ถ้าขึ้นเลขเวอร์ชัน แปลว่า server คุยกับ agent ได้ ถ้าไม่ขึ้น ให้เช็ก 3 อย่าง
firewall เครื่อง agent เปิด 10050 แล้ว, `Server=` ในไฟล์ตั้งค่าเป็น IP ของ server จริง,
และ `sudo systemctl status zabbix-agent2` ขึ้น running

## 5. เพิ่ม host ในหน้าเว็บ Zabbix (ถ้าไม่ได้ใช้ HostMetadata)

Data collection > Hosts > Create host

- Host name = ค่า `Hostname=` ในข้อ 3
- Host groups = Linux servers
- Templates = Linux by Zabbix agent active
- Interfaces > Add > Agent: ใส่ IP ของเครื่อง agent พอร์ต 10050

กด Add แล้วรอ 1 ถึง 2 นาที ไอคอน ZBX จะเป็นสีเขียว
