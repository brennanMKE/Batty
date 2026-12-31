// ProcessOpenFileLabelTests.swift

@testable import BattyHostTerminals
@testable import BattySystemSupport
@testable import BattyHostTestSupport
import Testing

struct ProcessOpenFileLabelTests {
    private typealias Descriptor = ProcessInspector.OpenFileDescriptor

    @Test func fileShowsItsPath() {
        #expect(Descriptor(id: 3, kind: .file, path: "/tmp/a").displayText == "/tmp/a")
    }

    @Test func fileWithoutAPathIsUnresolved() {
        #expect(Descriptor(id: 3, kind: .file).displayText == "(unresolved)")
    }

    @Test func socketPipeAndOtherShowTheirWord() {
        #expect(Descriptor(id: 3, kind: .socket).displayText == "socket")
        #expect(Descriptor(id: 3, kind: .pipe).displayText == "pipe")
        #expect(Descriptor(id: 3, kind: .other).displayText == "other")
    }

    @Test func aNonFileWithAPathShowsBoth() {
        #expect(Descriptor(id: 3, kind: .other, path: "anon_inode:[eventfd]").displayText == "other anon_inode:[eventfd]")
    }
}
