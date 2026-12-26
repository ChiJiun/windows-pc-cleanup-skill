"""命令列遮蔽。案例和 tests/run-tests.ps1 的 Protect-PccCmd、Hide-PccUser 相同，另加 Linux／macOS 的寫法。"""
from __future__ import annotations

import time
import unittest

from helper import Base, mask

# 已知格式的 token 在執行時才組出來，repo 裡不放長得像真 token 的字串
GHP, GHO = "ghp_" + "a1B2" * 9, "gho_" + "c3D4" * 9
PAT, SK, XOX = "github_pat_" + "a1B2_" * 8, "sk-" + "proj-Ab12" * 3, "xoxb-" + "1234-abcd-" * 3
HF = "hf_" + "Ab1c" * 9
JWT = "eyJ" + "hbGci" * 4 + ".eyJ" + "zdWIi" * 4 + "." + "s1G_-" * 6

MASK = [
    ("tool --secret-key=xyz123secret", "xyz123secret"), ("git clone https://ghp_abc123tok@github.com/o/r.git", "ghp_abc123tok"), ("mysql -u root -p hunter2pw", "hunter2pw"),
    ('curl -H "Authorization: Bearer abc.def.ghi" https://x', "abc.def.ghi"), ('curl -H "Authorization: Basic dXNlcjpwYXNz"', "dXNlcjpwYXNz"), ('tool --api-key "k v secret"', "k v secret"),
    ("MY_TOKEN=tokval123 node x.js", "tokval123"), ("tool --no-auth --token tokval456", "tokval456"), ("tool auth token tokval789", "tokval789"),
    ("tool --password 12345", "12345"), ("tool --token 123456", "123456"), ("curl https://bob:pw9secret@host/x", "pw9secret"), ('tool --token=abc --password "p w"', "p w"),
    ("curl -u bob:hunter2pw https://x", "hunter2pw"), ("curl --user bob:hunter2pw https://x", "hunter2pw"), ('curl -u "bob:hunter 2pw" https://x', "hunter 2pw"), ("curl --user=bob:hunter2pw x", "hunter2pw"),
    ("curl --proxy-user bob:hunter2pw x", "hunter2pw"), ("curl -ubob:hunter2pw https://x", "hunter2pw"),
    ("mysql -uroot -phunter2pw db", "hunter2pw"), ("/usr/bin/mysqldump -uroot -p12345678 db", "12345678"), ("mariadb -u root -phunter2pw", "hunter2pw"), ("mysqlsh -uroot -phunter2pw", "hunter2pw"),
    ("7z a -phunter2pw a.7z x", "hunter2pw"), ('/opt/7za x -p"hunter 2pw" a.7z', "hunter 2pw"), ("rar a -hphunter2pw a.rar x", "hunter2pw"), ("unrar x -phunter2pw a.rar", "hunter2pw"),
    ("sqlcmd -S srv -U sa -P hunter2pw", "hunter2pw"), ("sqlcmd -S srv -U sa -Phunter2pw -Q x", "hunter2pw"), ('bcp t out f -U sa -P "hunter 2pw"', "hunter 2pw"),
    ("PGPASSWORD=hunter2pw psql -h x", "hunter2pw"), ("MYSQL_PWD=hunter2pw mysql", "hunter2pw"), ("ngrok --authtoken tok12345 http 80", "tok12345"), ("tool --accesstoken tok12345", "tok12345"),
    ("tool --apitoken=tok12345", "tok12345"), ("tool --dbpassword hunter2pw", "hunter2pw"),
    ("tool --pass hunter2pw", "hunter2pw"), ("tool --pass 12345", "12345"), ("tool pass=hunter2pw", "hunter2pw"), ("DB_PASS=hunter2pw node x", "hunter2pw"), ('tool --passphrase "my phrase"', "my phrase"),
    ("keytool -storepass hunter2pw -keypass hunter3pw", "hunter2pw"), ("keytool -storepass hunter2pw -keypass hunter3pw", "hunter3pw"), ("plink -pw hunter2pw host", "hunter2pw"), ("tool --pw=hunter2pw", "hunter2pw"),
    ("GH_PAT=patval123 node x", "patval123"), ("tool --pat patval123", "patval123"), ('curl --cookie "session=abc123xyz" https://x', "abc123xyz"),
    ("redis-cli -h host -a hunter2pw ping", "hunter2pw"), ('/usr/bin/redis-cli -a "hunter 2pw"', "hunter 2pw"),
    ('tool --conn "DefaultEndpointsProtocol=https;AccountName=acc;AccountKey=abcDEF123==;EndpointSuffix=core.windows.net"', "abcDEF123=="),
    ("tool Endpoint=sb://x.servicebus.windows.net/;SharedAccessKeyName=n;SharedAccessKey=abcDEF123=", "abcDEF123="),
    ('azcopy copy "https://acc.blob.core.windows.net/c?sv=2022-11-02&sig=abcDEF123%3D&se=2026" x', "abcDEF123%3D"), ('curl -H "Cookie: session=abc123xyz; other=val456" https://x', "abc123xyz"),
    ('curl -H "Cookie: session=abc123xyz; other=val456" https://x', "val456"), ("curl -H Cookie:session=abc123xyz https://x", "abc123xyz"),
    (f"tool {GHP} arg", GHP), (f"tool {GHO}", GHO), (f"git clone https://x/{PAT}", PAT), (f"tool --flag {SK}", SK), (f"slack {XOX}", XOX), (f"tool {HF}", HF), (f"tool {JWT} x", JWT), (f"tool {JWT} x", JWT[-12:]), (f"tool --x={JWT}", JWT),
    ("curl -b sid=abc123xyz https://x", "abc123xyz"), ('curl -sb "sid=abc123xyz; t=1" https://x', "abc123xyz"), ("ldapsearch -x -D cn=a -w hunter2pw -b dc=x", "hunter2pw"), ("ldapadd -whunter2pw", "hunter2pw"),
    ("smbclient //srv/share -U bob%hunter2pw", "hunter2pw"), ("smbclient -U 'DOM/bob%hunter2pw' //s/x", "hunter2pw"), ("rpcclient --user=bob%hunter2pw srv", "hunter2pw"),
    ("openssl enc -aes-256-cbc -k hunter2pw -in a", "hunter2pw"), ("openssl enc -aes-256-cbc -K 00112233aabb -iv 0 -in a", "00112233aabb"), ("openssl rsa -passin pass:hunter2pw -in k", "hunter2pw"),
    ("npm publish --otp 123456", "123456"), ("npm publish --otp=123456", "123456"), ("curl https://b.s3.amazonaws.com/k?X-Amz-Date=1&X-Amz-Signature=abcdef0123&x=1", "abcdef0123"),
    ("curl https://d.cloudfront.net/k?Signature=abcdef0123&x=1", "abcdef0123"), ("git clone https://bob:p@ss9word@host/x", "ss9word"), ("psql postgres://bob:a@b@cSECRET@db:5432/x", "cSECRET"),
    ("zip -r -P hunter2pw a.zip d", "hunter2pw"), ("zip -rP hunter2pw a.zip d", "hunter2pw"), ("/usr/bin/unzip -Phunter2pw a.zip", "hunter2pw"), ('unzip -P "hunter 2pw" a.zip', "hunter 2pw"),
    ("mosquitto_pub -h h -u bob -P hunter2pw -t a -m b", "hunter2pw"), ("mosquitto_sub -P 12345 -t a", "12345"), ("xfreerdp /u:bob /p:hunter2pw /v:h", "hunter2pw"), ("xfreerdp3 /v:h '/p:hunter 2pw'", "hunter 2pw"),
    ('/usr/bin/sdl-freerdp /p:"hunter 2pw" /v:h', "hunter 2pw"), ("wlfreerdp /gp:hunter2pw /pth:0123abcd /v:h", "hunter2pw"), ("wlfreerdp /gp:hunter2pw /pth:0123abcd /v:h", "0123abcd"),
    ("curl -E c.pem:hunter2pw https://x", "hunter2pw"), ("curl -sE c.pem:hunter2pw https://x", "hunter2pw"), ("curl --cert /a/c.pem:hunter2pw https://x", "hunter2pw"), ("curl --proxy-cert=c.pem:hunter2pw https://x", "hunter2pw"),
    ("curl -E 'a\\:b.pem:hunter 2pw' https://x", "hunter 2pw"),
    ("sshpass -p 123456 ssh h", "123456"), ("/usr/bin/sshpass -p 8080 ssh -p 22 h", "8080"), ("sshpass -p123456 ssh h", "123456"),
]
KEEP = [
    "node --no-auth server.js", "llm --tokens 5", "llm --max-tokens=4096 --max_tokens 100", "git credential fill", "gh auth login", "docker run -p 8080:80 -p 8080 img", "node --disable-auth app.js --port 3000",
    "gcc -pthread -pipe -p8080 a.c", "tool -p8080", "mysql -u root db", "mysql -P3306 -h host db", "docker run -u 1000:1000 img", "git push -u origin main", "tool -u https://host:8080/x", "curl -u bob https://x",
    "tool -ufoo:bar", 'git commit -m "first pass at parser"', "tool --bypass cache", "compass run x", "cd /dev/pass store", "tool --passes 3", 'ffmpeg -i a.mp4 -pass 1 -af "highpass=f=200, lowpass=f=3000" out.mp4', "x264 --pass 2 in.y4m",
    "curl -o b https://x/-b", "grep -w word file", "git log -k x", "docker run -w /app img", "tool -b value", "ssh -b 10.0.0.1 h", "openssl s_client -connect h:443 -key k.pem", "smbclient -U bob //srv/share", "curl https://medium.com/@bob/x",
    "zip -r a.zip Photos -x b", "unzip -o a.zip -d /x/P", "mosquitto_pub -p 1883 -t a/P -m b", "xfreerdp /u:bob /v:h:3389 /port:3389", "tool /p:value", "curl -E c.pem --key k.pem https://x", "curl --cert-type P12 https://x:8080/a", "ssh -E log:file h",
    "tool --path /x --pattern abc", "tool task-0123456789-0123456789-abc", "tool design=abc", "python -m pip install passlib", "git format-patch -1", "tool sk-short", "tool ghp_short",
    "7z a a.7z -mx9 path/file", "rar a -r a.rar path", "redis-cli -h host ping", "tool -a value", "curl -sSu bob https://x", "curl -sSLo out.txt https://x:8080/a", "tar -xvu a:b", "tool --author bob", 'grep -P "a+b" file', "tool -P 5432",
]
CHAIN = [
    "sshpass -p SECRETX ssh h", "/usr/bin/sshpass -p SECRETX ssh h", "gopass --token SECRETX", "keepass -p SECRETX", "x --cookie-jar --token SECRETX", "x --cookie-jar -p SECRETX", "x --cookie-jar x -p SECRETX",
    "x --pass-through --token SECRETX", "x --pass --token SECRETX", "gopass token SECRETX", "x --cookie-jar password SECRETX", "x --pass /token SECRETX", "x --pass= --token SECRETX", "cookie=token SECRETX", "gopass --opt=-p SECRETX", 'x --pat --api-key "SECRETX y"',
    "tool --password -SECRETX", "tool --password -SECRETX next", "tool --token --SECRETX", "tool --password mySECRETX foo", "tool --secret=-SECRETX", "mysql -p -SECRETX",
    "tool --token SECRETX", "tool --token=SECRETX", "tool --token = SECRETX", "tool --token: SECRETX", "tool /password:SECRETX", "tool -password SECRETX", "MY_TOKEN=SECRETX node x", '{"token": "SECRETX"}', "tool --pwd 'SECRETX y'", "tool --passwd SECRETX",
    "tool --client-secret SECRETX", "tool --secret-key SECRETX", "tool --apikey SECRETX", "tool --api_key SECRETX", "tool --access-key SECRETX", "tool --private-key SECRETX", "tool --auth SECRETX", "tool --credential SECRETX", "tool --bearer SECRETX", "tool --tokens SECRETX",
    "tool --token-file SECRETX", "tool --no-auth --token SECRETX", 'curl -H "Authorization: Bearer SECRETX"', 'curl -H "Authorization: SECRETX"', "git clone https://u:SECRETX@h/r", "git clone https://SECRETX@h/r", "mysql -p SECRETX", 'mysql -p "SECRETX y"',
    "sshpass -pSECRETX ssh h", "sshpass -e mysql -uroot -pSECRETX", "x --cookie-jar -u bob:SECRETX", "x --cookie-jar --user bob:SECRETX", "curl -sSu bob:SECRETX https://x", "curl -fsSLubob:SECRETX https://x", 'curl -su "bob:SECRETX y" https://x',
    "//registry.npmjs.org/:_authToken=SECRETX", "npm config set _password=SECRETX", "npm --_password=SECRETX", "npm config set _auth=SECRETX",
    "curl --token Cookie: a=b; c=SECRETX", "x --cookie-jar -P SECRETX sqlcmd", "x --cookie-jar -a SECRETX redis-cli",
]


class MaskSecrets(Base):
    def test_values_are_masked(self):
        for text, secret in MASK:
            with self.subTest(text.replace(secret, "…")):
                m = mask.mask_secrets(text)
                self.assertNotIn(secret, m)
                self.assertIn("***", m)

    def test_harmless_arguments_are_kept(self):
        for text in KEEP:
            with self.subTest(text):
                self.assertEqual(mask.mask_secrets(text), text)

    def test_chained_flags_do_not_leak(self):
        for text in CHAIN:
            for loose in (False, True):
                with self.subTest(text, loose=loose):
                    m = mask.mask_secrets(text, loose)
                    self.assertNotIn("SECRETX", m)
                    self.assertIn("***", m)

    def test_only_the_secret_is_replaced(self):
        for text, want in (
                ("curl -u bob:hunter2pw https://x", "curl -u bob:*** https://x"), ("mysql -uroot -phunter2pw db", "mysql -uroot -p*** db"), (f"tool {GHP} arg", "tool *** arg"),
                ("sshpass -p SECRETX ssh h", "sshpass -p *** ssh h"), ("gopass --token SECRETX ls", "gopass *** *** ls"), ('tool --password "a token b" --x 1', "tool --password *** --x 1")):
            self.assertEqual(mask.mask_secrets(text), want)

    def test_argv_boundaries_mask_values_with_spaces(self):
        """/proc/<pid>/cmdline 保留參數邊界：值裡有空白、引號時整段都要遮。"""
        for argv in (["tool", "--password", "aa SECRETX bb"], ["tool", "--password=aa SECRETX bb"], ["tool", "--password", 'aa" SECRETX bb'], ["tool", "PASSWORD=it's SECRETX x"],
                     ["mysql", "-p", "aa SECRETX"], ["curl", "-u", "bob:aa SECRETX"], ["smbclient", "//s/x", "-U", "bob%aa SECRETX"], ["curl", "-b", "a=b; c=SECRETX"], ["ldapsearch", "-w", "aa SECRETX"], ["openssl", "enc", "-k", "aa SECRETX"], ["zip", "-P", "aa SECRETX", "a.zip"], ["xfreerdp", "/p:aa SECRETX"], ["curl", "-E", "my c.pem:aa SECRETX"], ["curl", "-H", "Authorization: Bearer SECRETX"], ["curl", "-H", "Cookie: a=b; c=SECRETX"], ["tool", "--token", "line1\nSECRETX"]):
            with self.subTest(argv):
                self.assertNotIn("SECRETX", mask.protect_command(argv))
        self.assertEqual(mask.protect_command(["tool", "--name", "a b", "--x=1"]), 'tool --name "a b" --x=1')

    def test_ps_output_without_boundaries_is_masked_to_next_flag(self):
        """macOS 的 ps 沒有參數邊界：密碼裡有空白時，要遮到下一個旗標。"""
        self.assertEqual(mask.protect_command("tool --password aa SECRETX bb --port 80"), "tool --password *** --port 80")
        self.assertNotIn("SECRETX", mask.protect_command("tool --token=aa SECRETX"))

    def test_long_values_are_masked_before_truncation(self):
        """值很長而且含空白：先截短的話找不到結尾，開頭會露出來。"""
        for n in (900, 5000, 40000):
            long = "SECRETX " + "ab cd " * (n // 6)
            for argv in (["tool", "--password", long], ["tool", f"--password={long}"], ["sh", "-c", f"tool --password '{long}' --x"], ["tool", "--conn", f"Pwd={long};x"], ["mysql", "-p", long], ["curl", "-u", "bob:" + long]):
                with self.subTest(argv[1], n=n):
                    self.assertNotIn("SECRETX", mask.protect_command(argv))
            for line in (f"tool --password {long}", f'tool --password "{long}', f"tool --password '{long}' --x", f'curl -u "bob:{long}'):
                self.assertNotIn("SECRETX", mask.protect_command(line))
            self.assertNotIn("SECRETX", mask.mask_secrets(f'tool --password "{long}'))

    def test_long_input_is_fast(self):
        t0 = time.monotonic()
        for s in ("ab-" * 10000, "pass-" * 6000, "sk-" * 10000, "token_" * 5000, "pass=" * 1000, "token " * 1000, "token=" * 40000, "cookie:" * 9000, "-p token=" * 9000, "https://a@" * 9000):
            mask.protect_command(s)
            mask.protect_command([s])
        self.assertLess(time.monotonic() - t0, 10)  # 本機約 1 秒；以前重複的 token= 就要 4 秒


class HideUser(Base):
    rules = mask.hide_rules("/home/alice", "alice", "alice-laptop.example")

    def test_personal_names_are_replaced(self):
        for text, bad in (("file:///x%2Fhome%2Falice%2Fproj %2Fhome%2Falice%2Fproj", "alice"), ("run --cd /home/alice/proj", "alice"), ("/Users/bob/Library/x", "bob"), ("--dir=/home/bob/x", "bob"),
                          ("/data/alice/run --user alice", "alice"), ("ping alice-laptop.example", "laptop"), ("ssh ALICE-LAPTOP", "LAPTOP")):
            with self.subTest(text):
                self.assertNotIn(bad, mask.hide_user(text, self.rules))
        self.assertEqual(mask.hide_user("/home/alice/proj --keep this", self.rules), "~/proj --keep this")

    def test_generic_and_short_names_are_kept(self):
        rules = mask.hide_rules("/home/user", "user", "ubuntu")
        self.assertEqual(mask.hide_user("chrome --user-data-dir=/d ubuntu", rules), "chrome --user-data-dir=/d ubuntu")
        self.assertEqual(mask.hide_user("/home/user/proj", rules), "~/proj")
        self.assertEqual(mask.hide_user("run /home/username/x", rules), "run /home/<user>/x")
        self.assertEqual(mask.hide_user("ab --x", mask.hide_rules("/home/ab", "ab", "h")), "ab --x")


if __name__ == "__main__":
    unittest.main()
