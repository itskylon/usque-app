import Foundation

enum PolicyFeedChecks {
    static func run() throws {
        func check(_ condition: Bool, line: Int = #line) throws {
            guard condition else { throw EngineError.rejected("PROXY_FEED_CHECK_LINE_\(line)") }
        }
        func parsed(_ text: String) throws -> [ProxyNode] { try ProxyFeeds.parse(Data(text.utf8)) }
        func encoded(_ text: String) -> String { Data(text.utf8).base64EncodedString() }
        let uuid = "12345678-1234-4000-a000-000000000000"
        let clash = """
        mixed-port: 5555
        proxies:
          - {name: "SG, demo", type: socks5, server: a.example, port: 1080, username: 'an, account', password: "a#b:c"} # remark
          - name: "HK #2"
            server: "2001:db8::2"
            port: 8443
            type: vmess
            uuid: \(uuid)
            tls: true
            network: ws
            ws-opts:
              path: /abc
              headers:
                Host: b.example
        proxy-groups:
          - { name: Auto, type: url-test, proxies: ["SG, demo", "HK #2"] }
        rules:
          - MATCH,DIRECT
        """
        let yaml = try parsed(clash)
        try check(yaml.count == 2 && yaml[0].name == "SG, demo" && yaml[0].password == "a#b:c")
        try check(yaml[0].username == "an, account" && yaml[1].host == "2001:db8::2")
        try check(yaml[1].name == "HK #2" && yaml[1].options["uuid"] == uuid)
        try check(yaml[1].options["ws-host"] == "b.example" && yaml[1].options["ws-path"] == "/abc")
        let inline = try parsed("proxies: [{name: Singapore, type: socks5, server: a.example, port: 1080}]")
        try check(inline.first?.name == "Singapore")
        let shadow = try parsed("socks://\(encoded("demo:pw@a.example:1080"))#SG")
        try check(shadow.first?.username == "demo" && shadow.first?.password == "pw")
        let surge = try parsed("""
        [General]
        Bad = http, a.example, 443
        [Proxy]
        [Demo] SG = http, edge.example, 8080, "a,b", "pw#d"
        HK = socks5, edge.example, 1080, username=demo, password=a=b
        Tokyo = vmess, v.example, 443, username=\(uuid), tls=true, ws=true, ws-path=/ws
        [Rule]
        Nope = http, a.example, 443
        """)
        try check(surge.map(\.name) == ["[Demo] SG", "HK", "Tokyo"])
        try check(surge[0].username == "a,b" && surge[0].password == "pw#d" && surge[1].password == "a=b")
        try check(surge[2].options["uuid"] == uuid && surge[2].options["network"] == "ws")
        let json = try parsed(#"{"proxies":[{"name":"US","type":"http","server":"a.example","port":8080}],"rules":["MATCH,DIRECT"]}"#)
        try check(json.count == 1 && json[0].host == "a.example")
        let vmess = #"{"ps":"VM","add":"v.example","port":"443","id":"\#(uuid)","net":"ws","tls":"tls","host":"cdn.example","path":"/ws"}"#
        let links = """
        socks5://user:a%3Ab@[2001:db8::1]:1080#SG%201
        trojan://pw@t.example:443?sni=cdn.example#HK
        vmess://\(encoded(vmess))
        ss://\(encoded("aes-128-gcm:abc"))@s.example:8388#SS
        ss://\(encoded("aes-128-gcm:abc@s.example:8388"))#legacy
        vless://\(uuid)@edge.example:443?security=tls&type=ws&path=%2Fapi#VLESS
        """
        let nodes = try parsed(links)
        try check(nodes == (try parsed(encoded(links))))
        try check(nodes.map(\.name) == ["SG 1", "HK", "VM", "SS", "legacy", "VLESS"])
        try check(nodes[0].password == "a:b" && nodes[0].host == "2001:db8::1")
        try check(nodes[1].options["servername"] == "cdn.example" && nodes[2].options["ws-host"] == "cdn.example")
        try check(nodes[3].password == nodes[4].password && nodes[3].options["cipher"] == "aes-128-gcm")
        try check(nodes[5].options["ws-path"] == "/api")
        for invalid in ["", "https://example.test/subscribe?token=test", "socks5://127.0.0.1:1088",
                        "socks5://[::1]:1088", "http://0.0.0.0:1089", "DIRECT = http, remote.example, 1234",
                        "http://user:p%0D%0Aa@evil.example:88", "http://a.example:65536",
                        "proxies:\n- {name: x, type: http, server: bad host, port: 80}",
                        "proxies:\n- {name: x, type: http, server: host.example, port: 0}",
                        "proxies:\n- {name: x, type: http, server: host.example, port: true}",
                        "proxies:\n- {name: x, type: http, server: !tag, port: 80}",
                        "socks5://host.example:1010#duplicate\nsocks5://host.example:1011#duplicate",
                        String(repeating: "a", count: 4 * 1024 * 1024 + 1)] {
            try check((try? parsed(invalid)) == nil)
        }
        print("PASS proxy feed formats, metadata, limits and invalid targets")
    }
}
