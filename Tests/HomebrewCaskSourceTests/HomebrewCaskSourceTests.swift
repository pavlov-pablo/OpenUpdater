//
//  HomebrewCaskSourceTests.swift
//  OpenUpdater
//
//  Exercises the Homebrew catalogue parser and matcher against a fixture built from
//  real formulae.brew.sh records (firefox, firefox@esr, google-chrome, docker-desktop,
//  zoom) plus synthetic edge cases.
//

import Foundation
import XCTest

@testable import recipe_check

final class HomebrewCaskSourceTests: XCTestCase {
  private func fixture() throws -> Data {
    let url = try XCTUnwrap(
      Bundle.module.url(forResource: "casks", withExtension: "json", subdirectory: "Fixtures"))
    return try Data(contentsOf: url)
  }

  private func index(arch: String = "arm64") throws -> HomebrewCaskSource.Index {
    try HomebrewCaskSource.makeIndex(from: fixture(), arch: arch)
  }

  func testMatchesByBundleIDAndPrefersMainCaskOverVariant() throws {
    // firefox and firefox@esr both quit org.mozilla.firefox; the main cask wins.
    let entry = try XCTUnwrap(
      index().match(bundleID: "org.mozilla.firefox", appFileName: "Firefox.app"))
    XCTAssertEqual(entry.token, "firefox")
    XCTAssertEqual(entry.version, "162.0.1")
  }

  func testMatchesByAppNameWhenBundleIDUnknown() throws {
    let entry = try XCTUnwrap(
      index().match(bundleID: "com.example.unknown", appFileName: "Google Chrome.app"))
    XCTAssertEqual(entry.token, "google-chrome")
    XCTAssertEqual(entry.version, "159.0.8154.108")
  }

  func testAppNameMatchIsCaseInsensitive() throws {
    XCTAssertNotNil(try index().match(bundleID: "x", appFileName: "google chrome.APP"))
  }

  func testAmbiguousAppNameIsNotMatched() throws {
    XCTAssertNil(try index().match(bundleID: "x", appFileName: "Duplicate.app"))
  }

  func testSkipsUnversionedDeprecatedAndMalformedCasks() throws {
    let index = try index()
    XCTAssertNil(index.match(bundleID: "x", appFileName: "Some Tool.app"))
    XCTAssertNil(index.match(bundleID: "x", appFileName: "Old Thing.app"))
  }

  func testUsesRenamedTargetAndStripsBuildSuffix() throws {
    let index = try index()
    XCTAssertNil(index.match(bundleID: "x", appFileName: "Source Name.app"))
    let entry = try XCTUnwrap(index.match(bundleID: "x", appFileName: "Nice Name.app"))
    XCTAssertEqual(entry.version, "4.5.6")
    XCTAssertEqual(entry.rawVersion, "4.5.6,789")
  }

  func testCommaVersionFromRealCask() throws {
    let entry = try XCTUnwrap(
      index().match(bundleID: "com.docker.docker", appFileName: "Docker.app"))
    XCTAssertEqual(entry.version, "4.103.0")
  }

  func testPkgOnlyCaskWithoutAppArtifactIsNotMatched() throws {
    XCTAssertNil(try index().match(bundleID: "us.zoom.xos", appFileName: "zoom.us.app"))
  }

  func testIntelPicksMacOSVariationNeverLinux() throws {
    // Zoom has no app artifact, so check the URL choice through the parser directly
    // with a minimal cask that does.
    let json = """
      [{"token":"zz","tap":"homebrew/cask","version":"1.0",
        "url":"https://example.com/arm64/Z.dmg",
        "artifacts":[{"app":["Z.app"]}],
        "variations":{"x86_64_linux":{"url":"https://example.com/linux.tar.xz"},
                      "arm64_sonoma":{"url":"https://example.com/arm64-sonoma/Z.dmg"},
                      "sequoia":{"url":"https://example.com/intel/Z.dmg"}}}]
      """
    let intel = try HomebrewCaskSource.makeIndex(from: Data(json.utf8), arch: "x86_64")
    XCTAssertEqual(
      intel.match(bundleID: "x", appFileName: "Z.app")?.downloadURL?.absoluteString,
      "https://example.com/intel/Z.dmg")
    let arm = try HomebrewCaskSource.makeIndex(from: Data(json.utf8), arch: "arm64")
    XCTAssertEqual(
      arm.match(bundleID: "x", appFileName: "Z.app")?.downloadURL?.absoluteString,
      "https://example.com/arm64/Z.dmg")
  }

  func testReleaseOffersDownloadOnlyForKnownArchiveFormats() throws {
    let index = try index()
    let firefox = try XCTUnwrap(index.match(bundleID: "org.mozilla.firefox", appFileName: ""))
    let release = HomebrewCaskSource.release(for: firefox)
    XCTAssertEqual(release.version, "162.0.1")
    XCTAssertEqual(release.format, "dmg")
    XCTAssertNotNil(release.downloadURL)

    let odd = HomebrewCaskSource.Entry(
      token: "t", version: "1.0", rawVersion: "1.0",
      downloadURL: URL(string: "https://example.com/download?id=1"), homepage: nil)
    XCTAssertNil(HomebrewCaskSource.release(for: odd).downloadURL)

    // Packages run as administrator without a bundle-id check: manual update only.
    let pkg = HomebrewCaskSource.Entry(
      token: "p", version: "1.0", rawVersion: "1.0",
      downloadURL: URL(string: "https://example.com/Installer.pkg"), homepage: nil)
    XCTAssertNil(HomebrewCaskSource.release(for: pkg).downloadURL)
    XCTAssertNil(HomebrewCaskSource.release(for: pkg).format)
  }

  func testNormalizedVersion() {
    XCTAssertEqual(HomebrewCaskSource.normalizedVersion("1.2.3"), "1.2.3")
    XCTAssertEqual(HomebrewCaskSource.normalizedVersion("1.2.3,456"), "1.2.3")
    XCTAssertNil(HomebrewCaskSource.normalizedVersion("latest"))
    XCTAssertNil(HomebrewCaskSource.normalizedVersion(""))
    XCTAssertNil(HomebrewCaskSource.normalizedVersion("beta-2"))
  }

  func testNewerVersionIsDetectedByExistingComparator() {
    XCTAssertTrue(VersionCompare.isNewer("162.0.1", than: "161.0"))
    XCTAssertFalse(VersionCompare.isNewer("162.0.1", than: "162.0.1"))
  }
}
