//
//  HomebrewCaskSource.swift
//  OpenUpdater
//

import Foundation

/// Fallback version source backed by Homebrew's public cask catalogue
/// (`https://formulae.brew.sh/api/cask.json`).
///
/// Recipes cover a curated set of apps. Homebrew tracks thousands more, so for an
/// app with no recipe, no Sparkle feed and no App Store receipt, OpenUpdater can
/// still learn its latest version from the matching cask. Homebrew itself does not
/// need to be installed: only the public JSON catalogue is read.
///
/// Matching is deliberately conservative, because a wrong match would show a
/// bogus update:
/// 1. By bundle id, when a cask names the app's bundle id in its `uninstall`
///    `quit:` stanza (an exact, unambiguous link).
/// 2. Otherwise by the `.app` file name the cask installs (e.g. `Firefox.app`),
///    only when exactly one cask installs an app with that name. Variant casks
///    (`firefox@esr`, `…@beta`) are not considered for name matching.
///
/// Deprecated and disabled casks, casks without a real version (`latest`) and
/// casks from taps other than the main one are skipped.
enum HomebrewCaskSource {
  static let catalogueURL = URL(string: "https://formulae.brew.sh/api/cask.json")!

  /// How long a downloaded catalogue is reused before it is fetched again.
  static let maxCatalogueAge: TimeInterval = 6 * 60 * 60

  /// One usable cask, reduced to what a version check needs.
  nonisolated struct Entry: Equatable, Sendable {
    let token: String
    /// Normalized marketing version (`1.2.3` from Homebrew's `1.2.3,456`).
    let version: String
    /// Homebrew's raw version string, kept for the release tag.
    let rawVersion: String
    let downloadURL: URL?
    let homepage: URL?
  }

  /// Lookup tables built from the catalogue.
  nonisolated struct Index: Sendable {
    var byBundleID: [String: Entry] = [:]
    /// Lower-cased `.app` file name → every cask that installs an app with that name.
    var byAppName: [String: [Entry]] = [:]

    var isEmpty: Bool { byBundleID.isEmpty && byAppName.isEmpty }

    /// The cask for an installed app, or `nil` when none matches unambiguously.
    func match(bundleID: String, appFileName: String) -> Entry? {
      if let entry = byBundleID[bundleID] { return entry }
      guard let candidates = byAppName[appFileName.lowercased()], candidates.count == 1 else {
        return nil
      }
      return candidates[0]
    }
  }

  // MARK: - Parsing

  /// The subset of a cask record we read. Every field is optional so one odd record
  /// can't fail the whole catalogue.
  private nonisolated struct Cask: Decodable {
    let token: String?
    let tap: String?
    let version: String?
    let url: String?
    let homepage: String?
    let deprecated: Bool?
    let disabled: Bool?
    let artifacts: [Artifact]?
    let variations: [String: Variation]?

    nonisolated struct Variation: Decodable {
      let url: String?
    }
  }

  /// One entry of a cask's `artifacts` list. Only `app` and `uninstall` matter here;
  /// their values vary in shape (strings, arrays, dictionaries), so they're decoded
  /// leniently.
  private nonisolated struct Artifact: Decodable {
    var appNames: [String] = []
    var quitBundleIDs: [String] = []

    private struct Key: CodingKey {
      var stringValue: String
      var intValue: Int? { nil }
      init?(stringValue: String) { self.stringValue = stringValue }
      init?(intValue: Int) { nil }
    }

    init(from decoder: Decoder) throws {
      guard let container = try? decoder.container(keyedBy: Key.self) else { return }
      // `app` lists the bundle in the download, optionally followed by
      // `{"target": "Other Name.app"}` when the cask installs it under another name.
      if let key = Key(stringValue: "app"),
        let values = try? container.decode([Loose].self, forKey: key)
      {
        for value in values {
          if let target = value.target, !appNames.isEmpty {
            appNames[appNames.count - 1] = target
          } else if let name = value.string {
            appNames.append(name)
          }
        }
        // The catalogue also states where a single app lands, e.g.
        // `"target": "/Applications/Firefox.app"`; that is the name on disk.
        if appNames.count == 1, let key = Key(stringValue: "target"),
          let target = try? container.decode(String.self, forKey: key),
          target.lowercased().hasSuffix(".app")
        {
          appNames = [target]
        }
      }
      if let key = Key(stringValue: "uninstall"),
        let stanzas = try? container.decode([[String: Loose]].self, forKey: key)
      {
        for stanza in stanzas {
          quitBundleIDs += stanza["quit"]?.strings ?? []
        }
      }
    }
  }

  /// Decodes `T`, or `nil` when this element doesn't fit, so one malformed cask is
  /// skipped instead of failing the whole catalogue.
  private nonisolated struct Lenient<T: Decodable>: Decodable {
    let value: T?
    init(from decoder: Decoder) throws { value = try? T(from: decoder) }
  }

  /// A JSON value that may be a string, an array of strings, a `{"target": …}`
  /// dictionary, or anything else (ignored).
  private nonisolated struct Loose: Decodable {
    var strings: [String] = []
    var target: String?
    var string: String? { strings.first }

    init(from decoder: Decoder) throws {
      let container = try decoder.singleValueContainer()
      if let value = try? container.decode(String.self) {
        strings = [value]
      } else if let values = try? container.decode([String].self) {
        strings = values
      } else if let dictionary = try? container.decode([String: Loose].self) {
        target = dictionary["target"]?.string
      }
    }
  }

  /// Build the lookup index from the raw `cask.json` payload.
  nonisolated static func makeIndex(from data: Data, arch: String) throws -> Index {
    let casks = try JSONDecoder().decode([Lenient<Cask>].self, from: data).compactMap(\.value)
    var index = Index()
    for cask in casks {
      guard let token = cask.token, !token.isEmpty,
        cask.deprecated != true, cask.disabled != true,
        cask.tap == nil || cask.tap == "homebrew/cask",
        let rawVersion = cask.version, let version = normalizedVersion(rawVersion)
      else { continue }

      let entry = Entry(
        token: token,
        version: version,
        rawVersion: rawVersion,
        downloadURL: downloadURL(for: cask, arch: arch),
        homepage: cask.homepage.flatMap(URL.init(string:)))

      let artifacts = cask.artifacts ?? []
      for bundleID in artifacts.flatMap(\.quitBundleIDs) where !bundleID.isEmpty {
        // Several casks can quit the same app (`firefox` and `firefox@esr`). Prefer the
        // main cask; otherwise keep the first claim.
        if let existing = index.byBundleID[bundleID] {
          if isVariant(existing.token) && !isVariant(token) { index.byBundleID[bundleID] = entry }
        } else {
          index.byBundleID[bundleID] = entry
        }
      }
      guard !isVariant(token) else { continue }
      for appPath in artifacts.flatMap(\.appNames) {
        let name = (appPath as NSString).lastPathComponent.lowercased()
        guard name.hasSuffix(".app") else { continue }
        index.byAppName[name, default: []].append(entry)
      }
    }
    return index
  }

  /// Homebrew versions look like `1.2.3`, `1.2.3,456` (version plus build) or
  /// `latest` (unversioned). Returns the comparable part, or `nil` when there is none.
  nonisolated static func normalizedVersion(_ raw: String) -> String? {
    let trimmed = raw.trimmingCharacters(in: .whitespaces)
    guard !trimmed.isEmpty, trimmed.lowercased() != "latest" else { return nil }
    let head = trimmed.split(separator: ",", maxSplits: 1).first.map(String.init) ?? trimmed
    guard head.first?.isNumber == true else { return nil }
    return head
  }

  /// `firefox@esr`, `visual-studio-code@insiders`: alternate channels of another cask.
  nonisolated static func isVariant(_ token: String) -> Bool { token.contains("@") }

  /// macOS release names as Homebrew spells them in `variations`, newest first.
  private nonisolated static let macOSNames = [
    "golden_gate", "tahoe", "sequoia", "sonoma", "ventura", "monterey", "big_sur",
  ]

  /// The download for this Mac. The catalogue's top-level URL is the Apple Silicon
  /// build for the newest macOS. Intel builds live in `variations` under a bare macOS
  /// name (`sequoia`), while `arm64_…` keys are Apple Silicon and `…_linux` keys are
  /// Linux builds, which must never be picked.
  private nonisolated static func downloadURL(for cask: Cask, arch: String) -> URL? {
    var urlString = cask.url
    if arch == "x86_64", let variations = cask.variations,
      let intel = macOSNames.lazy.compactMap({ variations[$0]?.url }).first
    {
      urlString = intel
    }
    guard let urlString, let url = URL(string: urlString), url.scheme?.lowercased() == "https"
    else { return nil }
    return url
  }

  /// Archive format from the download URL's extension, or `nil` when the update
  /// should be shown but installed by hand ("Manual Update…").
  ///
  /// Only `.dmg` and `.zip` qualify: the installer checks that the app inside has the
  /// installed app's bundle id before replacing it. A `.pkg` runs as administrator
  /// with no such check, so packages found only through the catalogue are never
  /// installed automatically.
  nonisolated static func archiveFormat(for url: URL) -> String? {
    switch url.pathExtension.lowercased() {
    case "dmg": return "dmg"
    case "zip": return "zip"
    default: return nil
    }
  }

  // MARK: - Lookup

  /// The release for a matched cask, in the shape the other sources return.
  nonisolated static func release(for entry: Entry) -> ReleaseResult {
    let format = entry.downloadURL.flatMap(archiveFormat(for:))
    return ReleaseResult(
      tag: entry.rawVersion,
      version: entry.version,
      build: nil,
      changelogURL: nil,
      downloadURL: format == nil ? nil : entry.downloadURL,
      format: format,
      appStoreURL: nil)
  }

  // MARK: - Catalogue download & cache

  private static var cacheURL: URL {
    let base =
      (try? FileManager.default.url(
        for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true))
      ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches")
    return base.appendingPathComponent("\(AppBranding.title)/homebrew-cask.json")
  }

  /// Parse a catalogue off the main thread: it is tens of megabytes of JSON.
  private static func parse(_ data: Data) async throws -> Index {
    let arch = SystemArch.current
    return try await Task.detached(priority: .utility) {
      try makeIndex(from: data, arch: arch)
    }.value
  }

  /// Load the catalogue: the cached copy when it is fresh, otherwise a new download.
  /// A failed download falls back to a stale cached copy, so a network hiccup doesn't
  /// drop every Homebrew-backed app from the check.
  static func loadIndex() async throws -> Index {
    let fm = FileManager.default
    let fileURL = cacheURL
    let cached = try? Data(contentsOf: fileURL)
    let modified = (try? fm.attributesOfItem(atPath: fileURL.path)[.modificationDate]) as? Date
    if let cached, let modified, Date().timeIntervalSince(modified) < maxCatalogueAge,
      let index = try? await parse(cached)
    {
      return index
    }

    var request = URLRequest(url: catalogueURL)
    request.setValue(AppBranding.title, forHTTPHeaderField: "User-Agent")
    request.timeoutInterval = 60
    do {
      let (data, response) = try await HTTPClient.send(request)
      guard response.statusCode == 200 else {
        throw UpdateCheckError.badResponse(
          response.statusCode, CheckContext(url: catalogueURL, method: "GET"))
      }
      let index = try await parse(data)
      try? fm.createDirectory(
        at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
      try? data.write(to: fileURL, options: .atomic)
      return index
    } catch {
      if let cached, let index = try? await parse(cached) { return index }
      throw error
    }
  }
}
