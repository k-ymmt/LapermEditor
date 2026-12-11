import Foundation
import Testing
import LapermWeb

@Test func privateAndLocalHostsAreNotFetched() {
    for host in ["localhost", "LOCALHOST", "dev.localhost", "printer.local", "127.0.0.1", "127.1.2.3", "0.0.0.0", "10.0.0.1",
                 "10.255.255.255", "172.16.0.1", "172.31.255.255", "192.168.1.1", "169.254.1.1", "::1", "[::1]", "fc00::1",
                 "fd12::1", "fe80::1%en0", "::ffff:10.0.0.1", "",
                 // 10 進 4 組でない IPv4 の書き方(URLSession はループバックに解決する)
                 "2130706433", "0x7f000001", "0x7f.0.0.1", "0177.0.0.1", "127.1", "10.1", "0xa.0x0.0x0.0x1",
                 // 書き方の違い: 末尾の `.`、展開した IPv6、読めない IPv6
                 "localhost.", "127.0.0.1.", "0:0:0:0:0:0:0:1", "[0000:0000:0000:0000:0000:0000:0000:0001]", "fe80:0:0:0:0:0:0:1",
                 "FD00:1234::1", "0:0:0:0:0:ffff:c0a8:0101", "::ffff:192.168.0.1", "1:2:3", "::1::2", "fe80::zz"] {
        #expect(PrivateAddressRule.isPrivate(host: host), "\(host)")
    }
    for host in ["example.com", "www.example.co.jp", "localhost.example.com", "mylocal.example", "11.0.0.1", "172.15.0.1",
                 "172.32.0.1", "192.169.0.1", "8.8.8.8", "2001:db8::1", "::ffff:8.8.8.8", "256.1.1.1", "cafe.bed", "1e100.net",
                 "0x.example", "example.0x1", "example.com.", "2001:db8:0:0:0:0:0:1", "::ffff:8.8.8.8", "64:ff9b::808:808"] {
        #expect(!PrivateAddressRule.isPrivate(host: host), "\(host)")
    }
}
