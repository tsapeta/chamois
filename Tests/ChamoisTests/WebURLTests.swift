import Chamois
import ChamoisVM
import Testing

// `URL` (LLP 0007, URLs): fixed inputs, inputs with bases, all setters, `URLSearchParams` of a URL, and random inputs. The
// expected strings come from Node.js. The list has no `http://xn--/`, which Node.js accepts and the tests of the standard refuse.
private let urlScript = #"""
    const out = [];
    const show = (u) => [u.href, u.origin, u.protocol, u.username, u.password, u.host, u.hostname, u.port, u.pathname, u.search, u.hash].join(" | ");
    const attempt = (f) => { try { return f(); } catch (e) { return [e.name, e.code, e.message, e.input, e.base].join(":"); } };
    const esc = (s) => s.replace(/[^ -~]/g, (c) => "\\u" + c.charCodeAt(0).toString(16).padStart(4, "0"));
    const hashOf = (hash, text) => { for (let j = 0; j < text.length; j++) hash = (Math.imul(hash, 33) ^ text.charCodeAt(j)) | 0; return hash; };
    // One line for each group: a hash of all results.
    const group = (name, values, f) => { let hash = 5381; for (const v of values) hash = hashOf(hash, f(v)); out.push(esc(name) + " => " + hash); };
    const fixed = [
      "http://example.com", "HTTP://EXAMPLE.com:80/", "https://user:pa%20ss@example.com:8443/a/b/../c/./d?x=1&y=2#frag", "http://a/b c?d e#f g",
      "http://1.2.3.4/", "http://0x7f.1/", "http://256.1.1.1/", "http://1.2.3/", "http://4294967295/", "http://4294967296/", "http://0300.1/", "http://1.2.3.4.5/", "http://09.1/", "http://a.1/", "http://1./",
      "http://[::1]/", "http://[2001:db8::1:0:0:1]:8080/", "http://[::ffff:1.2.3.4]/", "http://[1:2:3:4:5:6:7:8]/", "http://[1::2::3]/", "http://[::1", "http://[::1%25eth0]/", "http://[1:2:3:4:5:6:7]/", "http://[::1.2.3]/",
      "http://bücher.de/", "http://xn--bcher-kva.de/", "http://ドメイン.テスト/", "http://faß.de/", "http://ex%41mple.com/", "http://exa mple.com/", "http://a%00b/", "http://a<b/", "http://%zz/", "http://A\u00adB.com/", "http://a..b/", "http://\u200d/", "http://☃.net/", "http://a_b.com/",
      "file:///a/b", "file://localhost/a", "file://host/a", "file:/a/b/../..", "file:c:\\x\\y", "file:///C|/a/../..", "file:", "file://a:80/", "file:///",
      "mailto:a@b.c", "data:text/plain,hello world #x", "javascript:alert(1)", "about:blank", "blob:https://a.b/c-d", "blob:file:///x", "urn:isbn:1", "foo://bar/baz", "foo://Bar:80/../x y", "foo:/a/../b", "foo:a/../b", "foo:///x", "foo://", "foo://a b/", "foo://[::1]/", "foo:/..//p", "web+demo:/.//not-a-host/",
      "", "a", "/a", "//a/b", "?x", "#y", "http:", "http://", "http:///a", "http:/a", "http:a", "https:\\\\a\\b\\c", " http://a/ \n", "ht\ntp://a/b\tc", "http://a:/", "http://a:65535/", "http://a:65536/", "http://a:1x/", "http://a:00080/", "http://:80/", "http://@/", "http://u@/x", "http://u:p@h", "http://u@v@h/", "http://:p@h/", "http://u:@h/", "ws://a:80/", "wss://a:443/x", "ftp://a:21/",
      "http://a/%7Bx%7d/{y}|z^`\"<>", "http://a/?q='\"<>`{}|^#'\"<>`{}|^", "foo:a?'\"<>#`", "http://a/é/日本?ü#ß", "http://a/\ud800x", "http://a/%", "http://a/%2e/%2E%2e/b", "http://a/b/%2e%2e", "http://a/b/..;/c", "http://a//b//../c", "1http://a", "h-t+t.p://x", "http//a", "://a", "http://a?b", "http://a#b", "http://a\\b", "http://a/b\\c?d\\e",
    ];
    const bases = [undefined, "http://base.com/dir/file?q#h", "https://u:p@b.org:99/x/y/", "file:///c:/d/e", "file://srv/share/f", "mailto:x@y", "foo://h/p/q", "foo:/p/q/r", "data:x", "http://base.com"];
    const relative = ["", "x", "./x", "../x", "../../../x", "/x", "//h/x", "?y", "#z", "x?y#z", "http:x", "https:x", "http:/x", "file:x", "file:/x", "c:/x", "C|/x", "/C:/x", "foo:x", "\\x", "..", ".", "a:b", "/..", "x/../..", "//", "///x", "?", "#", " x ", "x y", "%2e%2e/x"];
    for (const u of fixed) out.push(esc(JSON.stringify(u) + " => " + attempt(() => show(new URL(u)))));
    for (const b of bases) group("base " + b, relative, (r) => attempt(() => show(new URL(r, b))));
    const setters = {
      href: ["http://new/", "bad", ""], protocol: ["https", "https:", "ftp:x", "foo", "file", "1x", "", "wss:"], username: ["a b", "", "ü:@/", "x"], password: ["p:w", "", "@#?/"],
      host: ["h2", "h2:81", "h2:", "h2:80", "h2:99999", "", "a b", "[::1]:5", "h2/p", "h2?q", "h2:8x", "user@h3", "1.2.3", "h#x", ":80"], hostname: ["h2", "h2:81", "", "[::2]", "a/b", "ü.de", "0x10", "a b"],
      port: ["81", "80", "443", "", "abc", "8x", "65536", " 82", "8\t3", "-1", "0", "00090"], pathname: ["/p q", "p", "", "a/../b", "\\x", "?x#y", "//z", "%2e%2e/w", "/é"], search: ["?a b", "a", "", "?", "#x", "'\"", "ü"], hash: ["#a b", "a", "", "#", "`<>", "ü"],
    };
    const targets = ["http://h/p?q#f", "https://u:p@h:444/a/b", "file:///a/b", "file://h/c:/x", "foo://h/p", "foo:/p", "mailto:x", "data:a b #c", "foo:a  ?q", "ws://h", "http://1.2.3.4:5/"];
    for (const t of targets) for (const [name, values] of Object.entries(setters)) group(t + " " + name, values, (v) => attempt(() => { const u = new URL(t); u[name] = v; return show(u); }));
    group("canParse", fixed, (u) => URL.canParse(u) + "," + URL.canParse(u, "http://b/c") + "," + (URL.parse(u)?.href ?? null) + "," + (URL.parse(u, "foo:/x/y")?.href ?? null));
    group("searchParams", ["http://a/?x=1&y=%20+z&x=é", "http://a/", "foo:a?b=c#d"], (t) => { const u = new URL(t), p = u.searchParams; p.append("n", "a b&=#é"); const one = u.href; p.delete("x"); const two = u.href; u.search = "?q=1&q=2"; const three = p.getAll("q").join(); p.sort(); for (const k of [...p.keys()]) p.delete(k); return [one, two, three, u.href, JSON.stringify(u), String(u)].join(" "); });
    out.join("\n")
    """#

private let urlExpected = #"""
    "http://example.com" => http://example.com/ | http://example.com | http: |  |  | example.com | example.com |  | / |  | 
    "HTTP://EXAMPLE.com:80/" => http://example.com/ | http://example.com | http: |  |  | example.com | example.com |  | / |  | 
    "https://user:pa%20ss@example.com:8443/a/b/../c/./d?x=1&y=2#frag" => https://user:pa%20ss@example.com:8443/a/c/d?x=1&y=2#frag | https://example.com:8443 | https: | user | pa%20ss | example.com:8443 | example.com | 8443 | /a/c/d | ?x=1&y=2 | #frag
    "http://a/b c?d e#f g" => http://a/b%20c?d%20e#f%20g | http://a | http: |  |  | a | a |  | /b%20c | ?d%20e | #f%20g
    "http://1.2.3.4/" => http://1.2.3.4/ | http://1.2.3.4 | http: |  |  | 1.2.3.4 | 1.2.3.4 |  | / |  | 
    "http://0x7f.1/" => http://127.0.0.1/ | http://127.0.0.1 | http: |  |  | 127.0.0.1 | 127.0.0.1 |  | / |  | 
    "http://256.1.1.1/" => TypeError:ERR_INVALID_URL:Invalid URL:http://256.1.1.1/:
    "http://1.2.3/" => http://1.2.0.3/ | http://1.2.0.3 | http: |  |  | 1.2.0.3 | 1.2.0.3 |  | / |  | 
    "http://4294967295/" => http://255.255.255.255/ | http://255.255.255.255 | http: |  |  | 255.255.255.255 | 255.255.255.255 |  | / |  | 
    "http://4294967296/" => TypeError:ERR_INVALID_URL:Invalid URL:http://4294967296/:
    "http://0300.1/" => http://192.0.0.1/ | http://192.0.0.1 | http: |  |  | 192.0.0.1 | 192.0.0.1 |  | / |  | 
    "http://1.2.3.4.5/" => TypeError:ERR_INVALID_URL:Invalid URL:http://1.2.3.4.5/:
    "http://09.1/" => TypeError:ERR_INVALID_URL:Invalid URL:http://09.1/:
    "http://a.1/" => TypeError:ERR_INVALID_URL:Invalid URL:http://a.1/:
    "http://1./" => http://0.0.0.1/ | http://0.0.0.1 | http: |  |  | 0.0.0.1 | 0.0.0.1 |  | / |  | 
    "http://[::1]/" => http://[::1]/ | http://[::1] | http: |  |  | [::1] | [::1] |  | / |  | 
    "http://[2001:db8::1:0:0:1]:8080/" => http://[2001:db8::1:0:0:1]:8080/ | http://[2001:db8::1:0:0:1]:8080 | http: |  |  | [2001:db8::1:0:0:1]:8080 | [2001:db8::1:0:0:1] | 8080 | / |  | 
    "http://[::ffff:1.2.3.4]/" => http://[::ffff:102:304]/ | http://[::ffff:102:304] | http: |  |  | [::ffff:102:304] | [::ffff:102:304] |  | / |  | 
    "http://[1:2:3:4:5:6:7:8]/" => http://[1:2:3:4:5:6:7:8]/ | http://[1:2:3:4:5:6:7:8] | http: |  |  | [1:2:3:4:5:6:7:8] | [1:2:3:4:5:6:7:8] |  | / |  | 
    "http://[1::2::3]/" => TypeError:ERR_INVALID_URL:Invalid URL:http://[1::2::3]/:
    "http://[::1" => TypeError:ERR_INVALID_URL:Invalid URL:http://[::1:
    "http://[::1%25eth0]/" => TypeError:ERR_INVALID_URL:Invalid URL:http://[::1%25eth0]/:
    "http://[1:2:3:4:5:6:7]/" => TypeError:ERR_INVALID_URL:Invalid URL:http://[1:2:3:4:5:6:7]/:
    "http://[::1.2.3]/" => TypeError:ERR_INVALID_URL:Invalid URL:http://[::1.2.3]/:
    "http://b\u00fccher.de/" => http://xn--bcher-kva.de/ | http://xn--bcher-kva.de | http: |  |  | xn--bcher-kva.de | xn--bcher-kva.de |  | / |  | 
    "http://xn--bcher-kva.de/" => http://xn--bcher-kva.de/ | http://xn--bcher-kva.de | http: |  |  | xn--bcher-kva.de | xn--bcher-kva.de |  | / |  | 
    "http://\u30c9\u30e1\u30a4\u30f3.\u30c6\u30b9\u30c8/" => http://xn--eckwd4c7c.xn--zckzah/ | http://xn--eckwd4c7c.xn--zckzah | http: |  |  | xn--eckwd4c7c.xn--zckzah | xn--eckwd4c7c.xn--zckzah |  | / |  | 
    "http://fa\u00df.de/" => http://xn--fa-hia.de/ | http://xn--fa-hia.de | http: |  |  | xn--fa-hia.de | xn--fa-hia.de |  | / |  | 
    "http://ex%41mple.com/" => http://example.com/ | http://example.com | http: |  |  | example.com | example.com |  | / |  | 
    "http://exa mple.com/" => TypeError:ERR_INVALID_URL:Invalid URL:http://exa mple.com/:
    "http://a%00b/" => TypeError:ERR_INVALID_URL:Invalid URL:http://a%00b/:
    "http://a<b/" => TypeError:ERR_INVALID_URL:Invalid URL:http://a<b/:
    "http://%zz/" => TypeError:ERR_INVALID_URL:Invalid URL:http://%zz/:
    "http://A\u00adB.com/" => http://ab.com/ | http://ab.com | http: |  |  | ab.com | ab.com |  | / |  | 
    "http://a..b/" => http://a..b/ | http://a..b | http: |  |  | a..b | a..b |  | / |  | 
    "http://\u200d/" => TypeError:ERR_INVALID_URL:Invalid URL:http://\u200d/:
    "http://\u2603.net/" => http://xn--n3h.net/ | http://xn--n3h.net | http: |  |  | xn--n3h.net | xn--n3h.net |  | / |  | 
    "http://a_b.com/" => http://a_b.com/ | http://a_b.com | http: |  |  | a_b.com | a_b.com |  | / |  | 
    "file:///a/b" => file:///a/b | null | file: |  |  |  |  |  | /a/b |  | 
    "file://localhost/a" => file:///a | null | file: |  |  |  |  |  | /a |  | 
    "file://host/a" => file://host/a | null | file: |  |  | host | host |  | /a |  | 
    "file:/a/b/../.." => file:/// | null | file: |  |  |  |  |  | / |  | 
    "file:c:\\x\\y" => file:///c:/x/y | null | file: |  |  |  |  |  | /c:/x/y |  | 
    "file:///C|/a/../.." => file:///C:/ | null | file: |  |  |  |  |  | /C:/ |  | 
    "file:" => file:/// | null | file: |  |  |  |  |  | / |  | 
    "file://a:80/" => TypeError:ERR_INVALID_URL:Invalid URL:file://a:80/:
    "file:///" => file:/// | null | file: |  |  |  |  |  | / |  | 
    "mailto:a@b.c" => mailto:a@b.c | null | mailto: |  |  |  |  |  | a@b.c |  | 
    "data:text/plain,hello world #x" => data:text/plain,hello world%20#x | null | data: |  |  |  |  |  | text/plain,hello world%20 |  | #x
    "javascript:alert(1)" => javascript:alert(1) | null | javascript: |  |  |  |  |  | alert(1) |  | 
    "about:blank" => about:blank | null | about: |  |  |  |  |  | blank |  | 
    "blob:https://a.b/c-d" => blob:https://a.b/c-d | https://a.b | blob: |  |  |  |  |  | https://a.b/c-d |  | 
    "blob:file:///x" => blob:file:///x | null | blob: |  |  |  |  |  | file:///x |  | 
    "urn:isbn:1" => urn:isbn:1 | null | urn: |  |  |  |  |  | isbn:1 |  | 
    "foo://bar/baz" => foo://bar/baz | null | foo: |  |  | bar | bar |  | /baz |  | 
    "foo://Bar:80/../x y" => foo://Bar:80/x%20y | null | foo: |  |  | Bar:80 | Bar | 80 | /x%20y |  | 
    "foo:/a/../b" => foo:/b | null | foo: |  |  |  |  |  | /b |  | 
    "foo:a/../b" => foo:a/../b | null | foo: |  |  |  |  |  | a/../b |  | 
    "foo:///x" => foo:///x | null | foo: |  |  |  |  |  | /x |  | 
    "foo://" => foo:// | null | foo: |  |  |  |  |  |  |  | 
    "foo://a b/" => TypeError:ERR_INVALID_URL:Invalid URL:foo://a b/:
    "foo://[::1]/" => foo://[::1]/ | null | foo: |  |  | [::1] | [::1] |  | / |  | 
    "foo:/..//p" => foo:/.//p | null | foo: |  |  |  |  |  | //p |  | 
    "web+demo:/.//not-a-host/" => web+demo:/.//not-a-host/ | null | web+demo: |  |  |  |  |  | //not-a-host/ |  | 
    "" => TypeError:ERR_INVALID_URL:Invalid URL::
    "a" => TypeError:ERR_INVALID_URL:Invalid URL:a:
    "/a" => TypeError:ERR_INVALID_URL:Invalid URL:/a:
    "//a/b" => TypeError:ERR_INVALID_URL:Invalid URL://a/b:
    "?x" => TypeError:ERR_INVALID_URL:Invalid URL:?x:
    "#y" => TypeError:ERR_INVALID_URL:Invalid URL:#y:
    "http:" => TypeError:ERR_INVALID_URL:Invalid URL:http::
    "http://" => TypeError:ERR_INVALID_URL:Invalid URL:http://:
    "http:///a" => http://a/ | http://a | http: |  |  | a | a |  | / |  | 
    "http:/a" => http://a/ | http://a | http: |  |  | a | a |  | / |  | 
    "http:a" => http://a/ | http://a | http: |  |  | a | a |  | / |  | 
    "https:\\\\a\\b\\c" => https://a/b/c | https://a | https: |  |  | a | a |  | /b/c |  | 
    " http://a/ \n" => http://a/ | http://a | http: |  |  | a | a |  | / |  | 
    "ht\ntp://a/b\tc" => http://a/bc | http://a | http: |  |  | a | a |  | /bc |  | 
    "http://a:/" => http://a/ | http://a | http: |  |  | a | a |  | / |  | 
    "http://a:65535/" => http://a:65535/ | http://a:65535 | http: |  |  | a:65535 | a | 65535 | / |  | 
    "http://a:65536/" => TypeError:ERR_INVALID_URL:Invalid URL:http://a:65536/:
    "http://a:1x/" => TypeError:ERR_INVALID_URL:Invalid URL:http://a:1x/:
    "http://a:00080/" => http://a/ | http://a | http: |  |  | a | a |  | / |  | 
    "http://:80/" => TypeError:ERR_INVALID_URL:Invalid URL:http://:80/:
    "http://@/" => TypeError:ERR_INVALID_URL:Invalid URL:http://@/:
    "http://u@/x" => TypeError:ERR_INVALID_URL:Invalid URL:http://u@/x:
    "http://u:p@h" => http://u:p@h/ | http://h | http: | u | p | h | h |  | / |  | 
    "http://u@v@h/" => http://u%40v@h/ | http://h | http: | u%40v |  | h | h |  | / |  | 
    "http://:p@h/" => http://:p@h/ | http://h | http: |  | p | h | h |  | / |  | 
    "http://u:@h/" => http://u@h/ | http://h | http: | u |  | h | h |  | / |  | 
    "ws://a:80/" => ws://a/ | ws://a | ws: |  |  | a | a |  | / |  | 
    "wss://a:443/x" => wss://a/x | wss://a | wss: |  |  | a | a |  | /x |  | 
    "ftp://a:21/" => ftp://a/ | ftp://a | ftp: |  |  | a | a |  | / |  | 
    "http://a/%7Bx%7d/{y}|z^`\"<>" => http://a/%7Bx%7d/%7By%7D|z%5E%60%22%3C%3E | http://a | http: |  |  | a | a |  | /%7Bx%7d/%7By%7D|z%5E%60%22%3C%3E |  | 
    "http://a/?q='\"<>`{}|^#'\"<>`{}|^" => http://a/?q=%27%22%3C%3E`{}|^#'%22%3C%3E%60{}|^ | http://a | http: |  |  | a | a |  | / | ?q=%27%22%3C%3E`{}|^ | #'%22%3C%3E%60{}|^
    "foo:a?'\"<>#`" => foo:a?'%22%3C%3E#%60 | null | foo: |  |  |  |  |  | a | ?'%22%3C%3E | #%60
    "http://a/\u00e9/\u65e5\u672c?\u00fc#\u00df" => http://a/%C3%A9/%E6%97%A5%E6%9C%AC?%C3%BC#%C3%9F | http://a | http: |  |  | a | a |  | /%C3%A9/%E6%97%A5%E6%9C%AC | ?%C3%BC | #%C3%9F
    "http://a/\ud800x" => http://a/%EF%BF%BDx | http://a | http: |  |  | a | a |  | /%EF%BF%BDx |  | 
    "http://a/%" => http://a/% | http://a | http: |  |  | a | a |  | /% |  | 
    "http://a/%2e/%2E%2e/b" => http://a/b | http://a | http: |  |  | a | a |  | /b |  | 
    "http://a/b/%2e%2e" => http://a/ | http://a | http: |  |  | a | a |  | / |  | 
    "http://a/b/..;/c" => http://a/b/..;/c | http://a | http: |  |  | a | a |  | /b/..;/c |  | 
    "http://a//b//../c" => http://a//b/c | http://a | http: |  |  | a | a |  | //b/c |  | 
    "1http://a" => TypeError:ERR_INVALID_URL:Invalid URL:1http://a:
    "h-t+t.p://x" => h-t+t.p://x | null | h-t+t.p: |  |  | x | x |  |  |  | 
    "http//a" => TypeError:ERR_INVALID_URL:Invalid URL:http//a:
    "://a" => TypeError:ERR_INVALID_URL:Invalid URL:://a:
    "http://a?b" => http://a/?b | http://a | http: |  |  | a | a |  | / | ?b | 
    "http://a#b" => http://a/#b | http://a | http: |  |  | a | a |  | / |  | #b
    "http://a\\b" => http://a/b | http://a | http: |  |  | a | a |  | /b |  | 
    "http://a/b\\c?d\\e" => http://a/b/c?d\e | http://a | http: |  |  | a | a |  | /b/c | ?d\e | 
    base undefined => 53859951
    base http://base.com/dir/file?q#h => -1057876848
    base https://u:p@b.org:99/x/y/ => 1581670667
    base file:///c:/d/e => 402104891
    base file://srv/share/f => 2019248812
    base mailto:x@y => -1394964938
    base foo://h/p/q => 785062099
    base foo:/p/q/r => 994974491
    base data:x => 1559332566
    base http://base.com => -816198036
    http://h/p?q#f href => 2073278304
    http://h/p?q#f protocol => -1055408223
    http://h/p?q#f username => -1703231323
    http://h/p?q#f password => 226075079
    http://h/p?q#f host => -234802307
    http://h/p?q#f hostname => -1804987387
    http://h/p?q#f port => -1663427579
    http://h/p?q#f pathname => -660817689
    http://h/p?q#f search => -768192488
    http://h/p?q#f hash => -172118138
    https://u:p@h:444/a/b href => 2073278304
    https://u:p@h:444/a/b protocol => 1249827920
    https://u:p@h:444/a/b username => -305880731
    https://u:p@h:444/a/b password => -1195326898
    https://u:p@h:444/a/b host => -790516236
    https://u:p@h:444/a/b hostname => 1941431685
    https://u:p@h:444/a/b port => 1476575333
    https://u:p@h:444/a/b pathname => -1712402412
    https://u:p@h:444/a/b search => -2082836949
    https://u:p@h:444/a/b hash => -1217532122
    file:///a/b href => 2073278304
    file:///a/b protocol => 494128901
    file:///a/b username => -1710591483
    file:///a/b password => -1588332194
    file:///a/b host => -1098645022
    file:///a/b hostname => 2114780219
    file:///a/b port => -1086575611
    file:///a/b pathname => 573164798
    file:///a/b search => 2037005121
    file:///a/b hash => 783452614
    file://h/c:/x href => 2073278304
    file://h/c:/x protocol => 731900304
    file://h/c:/x username => 1181939397
    file://h/c:/x password => -1590325706
    file://h/c:/x host => 1354274666
    file://h/c:/x hostname => -1547561157
    file://h/c:/x port => 921238341
    file://h/c:/x pathname => -769536714
    file://h/c:/x search => -2091094423
    file://h/c:/x hash => 156927654
    foo://h/p href => 2073278304
    foo://h/p protocol => 489313669
    foo://h/p username => 1824566213
    foo://h/p password => 1625905526
    foo://h/p host => -1951789547
    foo://h/p hostname => 972666877
    foo://h/p port => -1448956515
    foo://h/p pathname => 167722774
    foo://h/p search => -626811351
    foo://h/p hash => -924132570
    foo:/p href => 2073278304
    foo:/p protocol => -591205627
    foo:/p username => -2063925243
    foo:/p password => 1696865790
    foo:/p host => 615079549
    foo:/p hostname => -1270066883
    foo:/p port => 1113052677
    foo:/p pathname => -1435489953
    foo:/p search => 335266881
    foo:/p hash => -837033146
    mailto:x href => 2073278304
    mailto:x protocol => 2079434149
    mailto:x username => -1749619451
    mailto:x password => 1107183422
    mailto:x host => 2009124670
    mailto:x hostname => -1526348539
    mailto:x port => 2146213125
    mailto:x pathname => 617909054
    mailto:x search => -131156159
    mailto:x hash => 52044486
    data:a b #c href => 2073278304
    data:a b #c protocol => -2109593243
    data:a b #c username => 991356933
    data:a b #c password => 174540958
    data:a b #c host => 2022982046
    data:a b #c hostname => 893893381
    data:a b #c port => 982683141
    data:a b #c pathname => -408910562
    data:a b #c search => -1431609823
    data:a b #c hash => 2146370502
    foo:a  ?q href => 2073278304
    foo:a  ?q protocol => -731218171
    foo:a  ?q username => -944813563
    foo:a  ?q password => 962338526
    foo:a  ?q host => -1469530658
    foo:a  ?q hostname => -731218171
    foo:a  ?q port => 1982968837
    foo:a  ?q pathname => -1296765346
    foo:a  ?q search => -71616351
    foo:a  ?q hash => -1905273338
    ws://h href => 2073278304
    ws://h protocol => 1908121469
    ws://h username => 35233669
    ws://h password => -1234352037
    ws://h host => -726133599
    ws://h hostname => -759449499
    ws://h port => -1462818203
    ws://h pathname => 524314619
    ws://h search => 205346404
    ws://h hash => -682349178
    http://1.2.3.4:5/ href => 2073278304
    http://1.2.3.4:5/ protocol => 1870971856
    http://1.2.3.4:5/ username => 2127495621
    http://1.2.3.4:5/ password => 922425437
    http://1.2.3.4:5/ host => 779742887
    http://1.2.3.4:5/ hostname => -1599379803
    http://1.2.3.4:5/ port => 1502865253
    http://1.2.3.4:5/ pathname => -303990019
    http://1.2.3.4:5/ search => -213482078
    http://1.2.3.4:5/ hash => 509188486
    canParse => 1303810657
    searchParams => 1679077609
    """#

private let randomURLScript = #"""
    const out = [];
    const show = (u) => [u.href, u.origin, u.protocol, u.username, u.password, u.host, u.hostname, u.port, u.pathname, u.search, u.hash].join(" | ");
    const attempt = (f) => { try { return f(); } catch (e) { return [e.name, e.code, e.message, e.input, e.base].join(":"); } };
    const esc = (s) => s.replace(/[^ -~]/g, (c) => "\\u" + c.charCodeAt(0).toString(16).padStart(4, "0"));
    const hashOf = (hash, text) => { for (let j = 0; j < text.length; j++) hash = (Math.imul(hash, 33) ^ text.charCodeAt(j)) | 0; return hash; };
    // One line for each group: a hash of all results.
    const group = (name, values, f) => { let hash = 5381; for (const v of values) hash = hashOf(hash, f(v)); out.push(esc(name) + " => " + hash); };
    const bases = [undefined, "http://base.com/dir/file?q#h", "https://u:p@b.org:99/x/y/", "file:///c:/d/e", "file://srv/share/f", "mailto:x@y", "foo://h/p/q", "foo:/p/q/r", "data:x", "http://base.com"];
    const names = ["protocol", "username", "password", "host", "hostname", "port", "pathname", "search", "hash"];
    let seed = 12345; const rnd = (n) => { seed = (Math.imul(seed, 1103515245) + 12345) & 0x7fffffff; return (seed >> 8) % n; };
    const parts = ["http", "https", "file", "foo", "ws", "data", ":", ":", "/", "/", "//", "\\", "@", "?", "#", ".", "..", "%2e", "%", "%41", "a", "B", "c.com", "1", "0x1f", "255", "[::1]", "[", "]", " ", "\t", "é", "ß", "日", "💩", "\ud800", "80", "443", "&", "=", "+", "'", "\"", "<", ">", "|", "^", "`", "{", "}", "~", "c:", "C|", "localhost", "\u0000", "-", "_", "\u00ad"].filter((part) => withAllCharacters || part.charCodeAt(0) < 0x80);
    let hash = 5381, ok = 0;
    for (let i = 0; i < 20000; i++) {
      let text = rnd(3) ? ["http://", "https://h", "file://", "foo:", "http:"][rnd(5)] : "";
      for (let k = rnd(8); k >= 0; k--) text += parts[rnd(parts.length)];
      const base = bases[rnd(3) ? 0 : rnd(bases.length)];
      const sets = rnd(3) === 0, name = names[rnd(names.length)], value = parts[rnd(parts.length)] + parts[rnd(parts.length)];
      const result = attempt(() => { const url = new URL(text, base); ok++; if (sets) url[name] = value; return show(url); });
      hash = hashOf(hash, result);
      if (i % 500 === 499) out.push(i + " " + hash + " " + ok);
    }
    out.join("\n")
    """#

private let randomURLExpected = #"""
    499 -291202636 212
    999 -681881037 429
    1499 -204155022 655
    1999 492837983 859
    2499 1400476132 1081
    2999 -1732728378 1312
    3499 -1406790898 1532
    3999 1654134359 1737
    4499 -383490932 1966
    4999 3193481 2187
    5499 -94873918 2416
    5999 -1244799488 2639
    6499 -425241763 2866
    6999 -1538496073 3095
    7499 -101351104 3322
    7999 -1305065348 3548
    8499 -119697620 3768
    8999 -109093528 3996
    9499 -687570053 4221
    9999 1183718438 4458
    10499 1085252700 4668
    10999 1937123314 4897
    11499 1785799977 5111
    11999 -75446207 5323
    12499 -15630199 5544
    12999 198541312 5766
    13499 302758987 5983
    13999 1482227855 6215
    14499 34802303 6425
    14999 1989725753 6652
    15499 -1829544880 6882
    15999 1625928373 7110
    16499 -761548160 7310
    16999 -216918923 7528
    17499 -1717323315 7751
    17999 -879097385 7969
    18499 -1985092787 8194
    18999 748208476 8426
    19499 -1145945005 8668
    19999 1286662476 8883
    """#

private let randomASCIIURLExpected = #"""
    499 -1426014474 213
    999 1833504081 426
    1499 -1294619087 647
    1999 -1140809229 860
    2499 1897998417 1069
    2999 -1832150798 1295
    3499 -112940720 1514
    3999 -662093216 1728
    4499 1341186360 1964
    4999 1021554607 2192
    5499 -1383023631 2416
    5999 1956562891 2639
    6499 -1266305380 2854
    6999 -1855509475 3084
    7499 766191580 3307
    7999 -1415197111 3534
    8499 -1238995817 3767
    8999 1586947726 3993
    9499 1817903865 4210
    9999 -372244353 4421
    10499 -1268706587 4627
    10999 -1336853874 4858
    11499 -926981259 5085
    11999 -230741506 5306
    12499 249879627 5531
    12999 -544381662 5740
    13499 1102717924 5955
    13999 1650910214 6196
    14499 531790229 6388
    14999 -1930414061 6606
    15499 -1124278479 6835
    15999 1435694970 7076
    16499 306312386 7275
    16999 -2134610392 7492
    17499 -600467567 7736
    17999 -1427927824 7961
    18499 -560399840 8190
    18999 1931295755 8414
    19499 -1591135917 8646
    19999 -682706803 8858
    """#

@Suite("URLs")
struct WebURLTests {
    @Test("URLs, bases, and setters match Node.js (interpreter, mapped image, JIT, AOT with UBSan, GC stress)")
    func matchesNode() throws {
        try checkInAllModes(urlScript, expected: urlExpected, name: "urls.js") { try $0.installWebGlobals() }
    }

    @Test("Random URLs match Node.js", arguments: [false, true])
    func randomURLs(withAllCharacters: Bool) throws {
        #if !canImport(Darwin)
        // Foundation refuses domain names that have both a character outside ASCII and one such as `"` or `{`.
        if withAllCharacters { return }
        #endif
        let vm = JSVM()
        try vm.installWebGlobals()
        let result = try vm.evaluate("const withAllCharacters = \(withAllCharacters);\n" + randomURLScript, moduleName: "random-urls.js")
        let difference = textDifference(vm.readString(result), withAllCharacters ? randomURLExpected : randomASCIIURLExpected)
        #expect(difference == nil)
    }
}
