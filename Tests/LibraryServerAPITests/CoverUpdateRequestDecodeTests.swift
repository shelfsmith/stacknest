// SPDX-License-Identifier: MIT
import Testing
import Foundation
import LibraryServerAPI

/// G72: 表紙の更新の本文は、文書のとおり `setCoverImageName`・`setCoverCropRect` を省ける（省いたら false）。
@Suite("CoverUpdateRequest decode (G72)")
struct CoverUpdateRequestDecodeTests {
    @Test func omittedSetFlagsDecodeAsFalse() throws {
        let json = #"{"coverImageName":"a.jpg"}"#
        let req = try JSONDecoder().decode(CoverUpdateRequest.self, from: Data(json.utf8))
        #expect(req.coverImageName == "a.jpg")
        #expect(req.setCoverImageName == false)
        #expect(req.coverCropRect == nil)
        #expect(req.setCoverCropRect == false)
    }

    @Test func fullBodyDecodesAsBefore() throws {
        let json = #"{"coverImageName":"a.jpg","setCoverImageName":true,"coverCropRect":"{}","setCoverCropRect":true}"#
        let req = try JSONDecoder().decode(CoverUpdateRequest.self, from: Data(json.utf8))
        #expect(req.coverImageName == "a.jpg")
        #expect(req.setCoverImageName == true)
        #expect(req.coverCropRect == "{}")
        #expect(req.setCoverCropRect == true)
    }
}
