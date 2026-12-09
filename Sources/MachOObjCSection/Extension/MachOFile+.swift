//
//  MachOFile+.swift
//
//
//  Created by p-x9 on 2024/07/19
//
//

import Foundation
@_spi(Support) import MachOKit
#if compiler(>=6.0) || (compiler(>=5.10) && hasFeature(AccessLevelOnImport))
internal import FileIO
#else
@_implementationOnly import FileIO
#endif

extension MachOFile {
    internal typealias File = MemoryMappedFile

    var fileHandle: File {
        FileHandleHolder.shared.fileHandle(
            for: fileHandleIdentity,
            initialize: {
                if let url {
                    return try! .open(url: url, isWritable: false)
                }
                guard let backingData else {
                    preconditionFailure("A Data-backed MachOFile must provide its backing data")
                }
                return try! File(data: backingData, isWritable: false)
            }
        )
    }
}

// MARK: - dyld cache
extension MachOFile {
    func cache(for address: UInt64) -> DyldCache? {
        guard let cache else { return nil }
        if let fullCache = cache._cachedFullCache {
            return fullCache.cache(for: address)
        }
        return (try? cache.locateValue { $0.fileOffset(of: address) })?.cache
    }

    /// Convert an address that is not slided into the actual cache it contains and the file offset in it.
    /// - Parameter address: address (unslid)
    /// - Returns: cache and file offset
    func cacheAndFileOffset(for address: UInt64) -> (DyldCache, UInt64)? {
        guard let cache else { return nil }
        if let fullCache = cache._cachedFullCache {
            return fullCache.cacheAndFileOffset(for: address)
        }
        guard let located = try? cache.locateValue({ $0.fileOffset(of: address) }) else {
            return nil
        }
        return (located.cache, located.value)
    }

    /// Converts the offset from the start of the main cache to the actual cache
    /// it contains and the file offset within that cache.
    /// - Parameter offset: Offset from the start of the main cache.
    /// - Returns: cache and file offset
    func cacheAndFileOffset(fromStart offset: UInt64) -> (DyldCache, UInt64)? {
        guard let cache else { return nil }
        return cacheAndFileOffset(
            for: cache.mainCacheHeader.sharedRegionStart + offset
        )
    }
}

// MARK: - FileIO
extension MachOFile {
    func fileHandleAndOffset(
        forAddress address: UInt64
    ) -> (File, UInt64)? {
        if !isLoadedFromDyldCache,
           let fileOffset = fileOffset(of: address) {
            return (fileHandle, fileOffset + numericCast(headerStartOffset))
        }

        if let cache,
           let (_cache, fileOffset) = cacheAndFileOffset(
            fromStart: address - cache.mainCacheHeader.sharedRegionStart
           ) {
            return (_cache.fileHandle, fileOffset)
        }

        return nil
    }

    func fileHandleAndOffset(
        forOffset offset: UInt64
    ) -> (File, UInt64)? {
        if !isLoadedFromDyldCache {
            return (fileHandle, offset + numericCast(headerStartOffset))
        }

        if let (_cache, fileOffset) = cacheAndFileOffset(
            fromStart: offset
           ) {
            return (_cache.fileHandle, fileOffset)
        }

        return nil
    }

    func fileHandleAndOffset(
        forResolvedValue resolved: ResolvedValue
    ) -> (File, UInt64)? {
        // ResolvedValue.offset follows fileHandleAndOffset(forOffset:)'s convention:
        // Mach-O file offset for ordinary files, main-cache-start offset for dyld cache images.
        fileHandleAndOffset(forOffset: resolved.offset)
    }

    func relativeListLocation(
        for entry: RelativeListListEntry
    ) -> (image: MachOFile, cache: DyldCache, fileOffset: UInt64)? {
        let offset: UInt64 = numericCast(entry.offset + entry.listOffset)

        guard let cache,
              let machO = cache._machO(at: entry.imageIndex)?.value else {
            return nil
        }

        guard let (cache, fileOffset) = machO.cacheAndFileOffset(fromStart: offset) else {
            return nil
        }

        return (machO, cache, fileOffset)
    }
}

// MARK: - rebase / bind
extension MachOFile {
    func isBind(
        _ offset: Int
    ) -> Bool {
        resolveBind(at: numericCast(offset)) != nil
    }

    func isBind(
        _ unresolvedValue: UnresolvedValue
    ) -> Bool {
        isBind(unresolvedValue.fieldOffset)
    }

    /// Resolves a rebase from an `UnresolvedValue`.
    ///
    /// If the Mach-O is backed by dyld shared cache(s):
    /// - find which cache actually contains this offset
    /// - ask that cache to resolve the rebase at its local file offset
    /// - return the resolved address together with the “offset from the main cache start”
    ///
    /// Otherwise (non-cache Mach-O):
    /// - resolve against the file directly
    ///
    /// If it cannot be resolved, we still return a `ResolvedValue` that contains:
    /// - the raw input value (unrebased)
    /// - file offset resolved from that raw value
    ///
    /// - Parameter unresolvedValue: position (file offset) and raw pointer value stored in the image
    /// - Returns: resolved value and offset
    func resolveRebase(
        _ unresolvedValue: UnresolvedValue
    ) -> ResolvedValue {
        let offset: UInt64 = numericCast(unresolvedValue.fieldOffset)

        if let (cache, _offset) = cacheAndFileOffset(
            fromStart: offset
        ) {
            let address = cache.resolveOptionalRebase(at: _offset) ?? unresolvedValue.value
            return .init(
                address: address,
                offset: address - cache.mainCacheHeader.sharedRegionStart
            )
        }

        if let address = resolveRebaseAddress(at: offset) {
            return .init(
                address: address,
                offset: fileOffset(of: address)!
            )
        }

        return .init(
            address: unresolvedValue.value,
            offset: fileOffset(of: unresolvedValue.value)!
        )
    }

    /// Returns the unslid address that a pointer stored in the image refers to.
    ///
    /// With chained fixups, a pointer field holds an encoded fixup rather
    /// than an address, so it is resolved as a rebase at its position.
    /// Values that are not rebases are returned as they are.
    ///
    /// For images in a dyld cache, the stored value is returned as it is.
    /// - Parameter unresolvedValue: position (file offset) and raw pointer value stored in the image
    func rebaseTargetAddress(
        of unresolvedValue: UnresolvedValue
    ) -> UInt64 {
        guard cache == nil,
              let address = resolveRebaseAddress(
                at: numericCast(unresolvedValue.fieldOffset)
              ) else {
            return unresolvedValue.value
        }
        return address
    }

    /// Resolves a rebase with MachOKit and returns its target as an unslid address.
    private func resolveRebaseAddress(at offset: UInt64) -> UInt64? {
        guard let resolved = resolveOptionalRebase(at: offset) else {
            return nil
        }
        // For ordinary Mach-O files, MachOKit returns the rebase target as an
        // offset from the preferred load address (VM offset), not as an address.
        // VM offsets can differ from file offsets, so convert it to an
        // unslid address before mapping it to a file offset.
        if isLoadedFromDyldCache {
            return resolved // already an unslid address
        }
        return (preferredLoadAddress ?? 0) + resolved
    }
}

// MARK: - Objective-C
extension MachOFile {
    var relativeMethodSelectorBaseAddressOffset: UInt64? {
        if let cache {
            if let fullCache = cache._cachedFullCache {
                return fullCache.relativeMethodSelectorBaseAddressOffset
            }
            return (try? cache.locateValue(\.relativeMethodSelectorBaseAddressOffset))?.value
        }

        return nil
    }

    func findObjCSection64(for section: ObjCMachOSection) -> Section64? {
        findObjCSection64(for: section.rawValue)
    }

    func findObjCSection32(for section: ObjCMachOSection) -> Section? {
        findObjCSection32(for: section.rawValue)
    }

    // [dyld implementation](https://github.com/apple-oss-distributions/dyld/blob/66c652a1f1f6b7b5266b8bbfd51cb0965d67cc44/common/MachOFile.cpp#L3880)
    func findObjCSection64(for name: String) -> Section64? {
        let segmentNames = [
            "__DATA", "__DATA_CONST", "__DATA_DIRTY"
        ]
        let segments = segments64
        for segment in segments {
            guard segmentNames.contains(segment.segmentName) else {
                continue
            }
            if let section = segment._section(for: name, in: self) {
                return section
            }
        }
        return nil
    }

    func findObjCSection32(for name: String) -> Section? {
        let segmentNames = [
            "__DATA", "__DATA_CONST", "__DATA_DIRTY"
        ]
        let segments = segments32
        for segment in segments {
            guard segmentNames.contains(segment.segmentName) else {
                continue
            }
            if let section = segment._section(for: name, in: self) {
                return section
            }
        }
        return nil
    }
}

extension MachOFile {
    var objcImageIndex: Int? {
        guard isLoadedFromDyldCache else { return nil }
        guard let cache else { return nil }
        if let located = cache._headerOptimizationRO64,
           let info = located.value.headerInfo(in: located.cache, for: self) {
            return info.index
        }
        if let located = cache._headerOptimizationRO32,
           let info = located.value.headerInfo(in: located.cache, for: self) {
            return info.index
        }
        return nil
    }
}

// MARK: - relative offset
extension MachOFile {
    /// Returns the position reached by moving `vmOffset` bytes in the VM
    /// address space from `fileOffset`.
    ///
    /// Relative offsets in Objective-C metadata are measured in the VM
    /// address space. In a Mach-O file, a segment's file offset can differ
    /// from its VM offset, so the displacement cannot be added to a file
    /// offset directly.
    /// - Parameters:
    ///   - fileOffset: Position of the base.
    ///     - Mach-O file: file offset from the start of the Mach-O header.
    ///     - Mach-O in a dyld cache file: offset from the start of the main cache.
    ///   - vmOffset: Signed distance from the base in the VM address space.
    /// - Returns: Position of the target, in the same convention as `fileOffset`.
    func fileOffset(
        from fileOffset: UInt64,
        addingVMOffset vmOffset: Int64
    ) -> UInt64? {
        // Offsets in a dyld cache are already in the VM address space.
        if isLoadedFromDyldCache {
            return Self.advance(fileOffset, by: vmOffset)
        }
        if is64Bit {
            return _fileOffset(from: fileOffset, addingVMOffset: vmOffset, in: segments64)
        } else {
            return _fileOffset(from: fileOffset, addingVMOffset: vmOffset, in: segments32)
        }
    }

    private func _fileOffset<Segments: Sequence>(
        from fileOffset: UInt64,
        addingVMOffset vmOffset: Int64,
        in segments: Segments
    ) -> UInt64? where Segments.Element: SegmentCommandProtocol {
        // Find the segment that contains the base by its file offset, then
        // the segment that contains the target by its address, in one pass.
        // The target is usually in the same segment as the base or in a later one.
        var target: UInt64? // unslid address of the target
        for segment in segments {
            let vmaddr = UInt64(segment.virtualMemoryAddress)
            if target == nil {
                let start = UInt64(segment.fileOffset)
                guard segment.fileSize > 0,
                      start <= fileOffset,
                      fileOffset - start < UInt64(segment.fileSize) else {
                    continue
                }
                guard let address = Self.advance(
                    vmaddr + (fileOffset - start),
                    by: vmOffset
                ) else {
                    return nil
                }
                target = address
            }
            if let target,
               vmaddr <= target,
               target - vmaddr < UInt64(segment.virtualMemorySize) {
                return target - vmaddr + UInt64(segment.fileOffset)
            }
        }
        // The target is in an earlier segment, or in none.
        guard let target else { return nil }
        return self.fileOffset(of: target)
    }

    private static func advance(_ value: UInt64, by offset: Int64) -> UInt64? {
        guard let value = Int64(exactly: value) else { return nil }
        let (result, overflow) = value.addingReportingOverflow(offset)
        guard !overflow, result >= 0 else { return nil }
        return UInt64(result)
    }
}
