import XCTest
import MachOObjCSection

final class MachOFileDataTests: XCTestCase {
    func testObjectiveCMetadataMatchesFileBackedImage() throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).executableURL)
        let file = try MachOFile(url: url)
        let data = try Data(contentsOf: url)
        let expectedImageInfo = try XCTUnwrap(file.objc.imageInfo)
        let expectedClassNames = try classNames(in: file)
        XCTAssertFalse(expectedClassNames.isEmpty)

        // Exercise both a standalone image and an image embedded in a larger buffer.
        for headerStartOffset in [0, 4096] {
            var buffer = Data(count: headerStartOffset)
            buffer.append(data)
            let machO = try MachOFile(data: buffer, headerStartOffset: headerStartOffset)

            let imageInfo = try XCTUnwrap(machO.objc.imageInfo)
            XCTAssertEqual(imageInfo.version, expectedImageInfo.version)
            XCTAssertEqual(imageInfo.flags, expectedImageInfo.flags)
            XCTAssertEqual(try classNames(in: machO), expectedClassNames)
        }
    }

    private func classNames(in machO: MachOFile) throws -> [String] {
        let classes = try XCTUnwrap(machO.objc.classes64)
        return try classes.map { cls in
            let data = try XCTUnwrap(cls.classROData(in: machO))
            return try XCTUnwrap(data.name(in: machO))
        }
    }
}
