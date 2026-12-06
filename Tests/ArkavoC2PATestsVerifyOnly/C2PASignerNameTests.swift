import ArkavoC2PAVerify
import Foundation
import os
import XCTest

/// `C2PASignerIdentity.commonName`: the CN in a certificate name, as arks reports it (RFC 4514, last RDN first).
final class C2PASignerNameTests: XCTestCase {
    private func cn(_ subject: String?) -> String? {
        C2PASignerIdentity(subject: subject, issuer: nil).commonName
    }

    func testTheProductionNamesGiveTheirCommonNames() {
        let identity = C2PASignerIdentity(
            subject: "L=Columbia,ST=Maryland,C=US,O=Arkavo,CN=Arkavo C2PA Signer",
            issuer: "L=Columbia,ST=Maryland,C=US,O=Arkavo,CN=Arkavo C2PA CA"
        )
        XCTAssertEqual(identity.commonName, "Arkavo C2PA Signer")
        XCTAssertEqual(identity.issuerCommonName, "Arkavo C2PA CA")
    }

    func testTheCommonNameIsFoundWhereverItIs() {
        XCTAssertEqual(cn("CN=Arkavo C2PA Signer,O=Arkavo"), "Arkavo C2PA Signer")
        XCTAssertEqual(cn("O=Arkavo, CN=Spaced Separators, C=US"), "Spaced Separators")
        XCTAssertEqual(cn("cn=lower case type"), "lower case type")
        XCTAssertEqual(cn("2.5.4.3=By OID,O=X"), "By OID")
        XCTAssertEqual(cn("commonName=Long Form"), "Long Form")
    }

    func testEscapesAreDecoded() {
        XCTAssertEqual(cn(#"CN=Doe\, John,O=Example"#), "Doe, John")
        XCTAssertEqual(cn(#"CN=A\+B\;C\<D\>E\"F\\G\=H,O=X"#), #"A+B;C<D>E"F\G=H"#)
        XCTAssertEqual(cn(#"CN=Caf\C3\A9,O=X"#), "Café")
        XCTAssertEqual(cn(##"CN=\#hash,O=X"##), "#hash")
        XCTAssertEqual(cn(#"CN=\ padded\ ,O=X"#), " padded ")
        XCTAssertEqual(cn("CN=Caf\u{E9} raw UTF-8"), "Caf\u{E9} raw UTF-8")
    }

    func testHexValuesElsewhereDontHideTheCommonName() {
        XCTAssertEqual(cn("1.3.6.1.4.1.311.60.2.1.3=#13025553,CN=Foo"), "Foo")
        XCTAssertEqual(cn("CN=Bar+2.5.4.97=#0C03414243,O=X"), "Bar")
        XCTAssertEqual(cn("2.5.4.97=#0c03414243"), nil)
    }

    func testUnescapedSpacesAroundAValueAreDropped() {
        XCTAssertEqual(cn("CN= Foo ,O=X"), "Foo")
        XCTAssertNil(cn("CN= ,O=X"))
    }

    func testMultiValuedRDNs() {
        XCTAssertEqual(cn("CN=Alice+UID=1234,O=Example"), "Alice")
        XCTAssertEqual(cn("UID=1234+CN=Bob,O=Example"), "Bob")
        XCTAssertEqual(cn(#"O=Example,UID=1\+2+CN=Carol"#), "Carol")
    }

    func testNoUsableCommonNameIsNil() {
        for subject in [
            nil,
            "",
            "O=Arkavo,C=US",              // no CN
            "CN=,O=X",                    // empty CN
            "CN=One,CN=Two",              // ambiguous
            "CN=One+CN=Two",
            "CN=#0C0548656C6C6F",         // a CN in BER hex form isn't decoded
            "O=#0C0,CN=X",                // odd hex digits
            "O=#0G,CN=X",                 // not hex
            "O=#,CN=X",                   // no digits
            "O=#0C00 ,CN=X",              // text after the hex
            #"CN=Dangling\"#,            // dangling escape
            #"CN=Bad\4"#,                 // half a hex escape
            #"CN=Bad\qescape"#,           // escape of a character that needs none
            #"CN=Un"quoted,O=X"#,         // a quote must be escaped
            "CN=semi;colon",
            "=NoType",
            "C N=space in type",
            "NoEquals",
            "CN=A,",                      // empty RDN at the end
            #"CN=\FF\FE"#,                // not UTF-8
        ] as [String?] {
            XCTAssertNil(cn(subject), "expected nil for \(subject ?? "nil")")
        }
    }

    func testCommonNamesThatCouldDisplayAsSomethingElseAreNil() {
        XCTAssertNil(cn(#"CN=Line\0Abreak"#))
        XCTAssertNil(cn("CN=Evil\u{202E}gpj.exe"))
        XCTAssertNil(cn("CN=Mark\u{200F}ed"))
        XCTAssertNil(cn("CN=Bell\u{07}"))
        XCTAssertNil(cn("CN=Two\u{2028}Lines"))
    }

    func testTheFullNameStaysAvailable() {
        let identity = C2PASignerIdentity(subject: "O=Arkavo,C=US", issuer: nil)
        XCTAssertNil(identity.commonName)
        XCTAssertEqual(identity.subject, "O=Arkavo,C=US")
    }
}
