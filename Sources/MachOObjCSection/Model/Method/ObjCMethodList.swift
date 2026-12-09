//
//  ObjCMethodList.swift
//
//
//  Created by p-x9 on 2024/05/16
//
//

import Foundation
@_spi(Support) import MachOKit

// https://github.com/apple-oss-distributions/objc4/blob/01edf1705fbc3ff78a423cd21e03dfc21eb4d780/runtime/objc-runtime-new.h#L707

// https://github.com/apple-oss-distributions/dyld/blob/25174f1accc4d352d9e7e6294835f9e6e9b3c7bf/common/ObjCVisitor.h#L191

public struct ObjCMethodList: EntrySizeListProtocol {
    public typealias Entry = ObjCMethod

    /// Position of this list.
    ///
    /// The origin depends on where the Mach-O comes from.
    /// - Mach-O file: file offset from the start of the Mach-O header.
    /// - Mach-O in a dyld cache file: offset in the address space from the start (header) of the main cache.
    /// - Loaded Mach-O (`MachOImage`): offset from the start of the Mach-O header.
    public let offset: Int
    public let header: Header
    public let is64Bit: Bool
}

extension ObjCMethodList {
    init(
        ptr: UnsafeRawPointer,
        offset: Int,
        is64Bit: Bool
    ) {
        self.offset = offset
        self.header = ptr.assumingMemoryBound(to: Header.self).pointee
        self.is64Bit = is64Bit
    }
}

extension ObjCMethodList {
    public var isListOfLists: Bool {
        offset & 1 == 1
    }
}

extension ObjCMethodList {
    public static var flagMask: UInt32 { 0xffff0003 }
}

extension ObjCMethodList {
    typealias Mask = ObjCMethodListMask

    public var listKind: ObjCMethod.Kind {
        if usesRelativeOffsets {
            if usesOffsetsFromTypeBuffer {
                return .relativeDirectSelectorsAndTypes
            } else if usesOffsetsFromSelectorBuffer {
                return .relativeDirectSelectors
            }
            return .relativeIndirect
        }
        return .pointer
    }

    public var usesOffsetsFromTypeBuffer: Bool {
        header.entsizeAndFlags & Mask.usesTypeOffsets != 0
    }

    public var usesOffsetsFromSelectorBuffer: Bool {
        header.entsizeAndFlags & Mask.usesSelectorOffsets != 0
    }

    public var usesRelativeOffsets: Bool {
        header.entsizeAndFlags & Mask.isRelative != 0
    }
}

extension ObjCMethodList {
    func isValidEntrySize(is64Bit: Bool) -> Bool {
        switch listKind {
        case .pointer where is64Bit:
            MemoryLayout<ObjCMethod.Pointer64>.size == entrySize
        case .pointer:
            MemoryLayout<ObjCMethod.Pointer32>.size == entrySize
        case .relativeDirectSelectors:
            MemoryLayout<ObjCMethod.RelativeDirect>.size == entrySize
        case .relativeDirectSelectorsAndTypes:
            MemoryLayout<ObjCMethod.RelativeDirect>.size == entrySize
        case .relativeIndirect:
            MemoryLayout<ObjCMethod.RelativeInDirect>.size == entrySize
        }
    }
}

extension ObjCMethodList {
    public func methods(
        in machO: MachOImage
    ) -> [ObjCMethod] {
        guard !isListOfLists else {
            assertionFailure()
            return []
        }

        let ptr = machO.ptr.advanced(by: offset)
        let start = ptr.advanced(by: MemoryLayout<Header>.size)

        switch listKind {
        case .pointer:
            let sequence = MemorySequence(
                basePointer: start.assumingMemoryBound(
                    to: ObjCMethod.Pointer.self
                ),
                numberOfElements: count
            )
            let size = MemoryLayout<ObjCMethod.Pointer>.size
            return sequence
                .enumerated()
                .map {
                    ObjCMethod(
                        $1,
                        offset: entryOffset(at: $0, entrySize: size)
                    )
                }

        case .relativeDirectSelectors:
            let sequence = MemorySequence(
                basePointer: start.assumingMemoryBound(
                    to: ObjCMethod.RelativeDirect.self
                ),
                numberOfElements: count
            )
            let size = MemoryLayout<ObjCMethod.RelativeDirect>.size
            return sequence
                .enumerated()
                .map {
                    ObjCMethod(
                        $1,
                        at: start.advanced(by: size * $0),
                        offset: entryOffset(at: $0, entrySize: size),
                        isRelativeDirectType: false
                    )
                }

        case .relativeDirectSelectorsAndTypes:
            let sequence = MemorySequence(
                basePointer: start.assumingMemoryBound(
                    to: ObjCMethod.RelativeDirect.self
                ),
                numberOfElements: count
            )
            let size = MemoryLayout<ObjCMethod.RelativeDirect>.size
            return sequence
                .enumerated()
                .map {
                    ObjCMethod(
                        $1,
                        at: start.advanced(by: size * $0),
                        offset: entryOffset(at: $0, entrySize: size),
                        isRelativeDirectType: true
                    )
                }

        case .relativeIndirect:
            let sequence = MemorySequence(
                basePointer: start.assumingMemoryBound(
                    to: ObjCMethod.RelativeInDirect.self
                ),
                numberOfElements: count
            )
            let size = MemoryLayout<ObjCMethod.RelativeInDirect>.size
            return sequence
                .enumerated()
                .map {
                    ObjCMethod(
                        $1,
                        at: start.advanced(by: size * $0),
                        offset: entryOffset(at: $0, entrySize: size)
                    )
                }
        }
    }

    public func methods(
        in machO: MachOFile
    ) -> [ObjCMethod]? {
        guard !isListOfLists else {
            assertionFailure()
            return nil
        }

        let offset: UInt64 = numericCast(offset + MemoryLayout<Header>.size)
        guard let (fileHandle, fileOffset) = machO.fileHandleAndOffset(forOffset: offset) else {
            return nil
        }

        switch listKind {
        case .pointer where machO.is64Bit:
            let sequence: DataSequence<ObjCMethod.Pointer64> = fileHandle.readDataSequence(
                offset: fileOffset,
                numberOfElements: count,
                swapHandler: nil
            )
            let size = MemoryLayout<ObjCMethod.Pointer64>.size
            return sequence
                .enumerated()
                .map {
                    pointerMethod(
                        $1,
                        in: machO,
                        entryOffset: numericCast(offset) + $0 * size
                    )
                }
        case .pointer:
            let sequence: DataSequence<ObjCMethod.Pointer32> = fileHandle.readDataSequence(
                offset: fileOffset,
                numberOfElements: count,
                swapHandler: nil
            )
            let size = MemoryLayout<ObjCMethod.Pointer32>.size
            return sequence
                .enumerated()
                .map {
                    pointerMethod(
                        $1,
                        in: machO,
                        entryOffset: numericCast(offset) + $0 * size
                    )
                }

        case .relativeIndirect:
            let sequence: DataSequence<ObjCMethod.RelativeInDirect> = fileHandle.readDataSequence(
                offset: fileOffset,
                numberOfElements: count,
                swapHandler: nil
            )
            let size = MemoryLayout<ObjCMethod.RelativeInDirect>.size
            return sequence.enumerated()
                .map {
                    let offset = numericCast(offset) + $0 * size
                    let fileOffset = numericCast(fileOffset) + $0 * size
                    return indirectMethod(
                        $1,
                        in: machO,
                        fileHandle: fileHandle,
                        entryOffset: numericCast(offset),
                        fileOffset: numericCast(fileOffset)
                    )
                }

        case .relativeDirectSelectors:
            let sequence: DataSequence<ObjCMethod.RelativeDirect> = fileHandle.readDataSequence(
                offset: fileOffset,
                numberOfElements: count,
                swapHandler: nil
            )

            let size = MemoryLayout<ObjCMethod.RelativeDirect>.size
            let nameOffsetInCache = machO.relativeMethodSelectorBaseAddressOffset ?? 0
            return sequence.enumerated()
                .map {
                    let offset = numericCast(offset) + $0 * size
                    return directMethod(
                        $1,
                        in: machO,
                        entryOffset: numericCast(offset),
                        nameBaseOffset: nameOffsetInCache,
                        typeBaseOffset: nil
                    )
                }

        case .relativeDirectSelectorsAndTypes:
            let sequence: DataSequence<ObjCMethod.RelativeDirect> = fileHandle.readDataSequence(
                offset: fileOffset,
                numberOfElements: count,
                swapHandler: nil
            )

            let size = MemoryLayout<ObjCMethod.RelativeDirect>.size
            let nameOffsetInCache = machO.relativeMethodSelectorBaseAddressOffset ?? 0
            return sequence.enumerated()
                .map {
                    let offset = numericCast(offset) + $0 * size
                    return directMethod(
                        $1,
                        in: machO,
                        entryOffset: numericCast(offset),
                        nameBaseOffset: nameOffsetInCache,
                        typeBaseOffset: nameOffsetInCache // NOTE: offset from selector
                    )
                }
        }
    }
}

extension ObjCMethodList {
    private func pointerMethod(
        _ pointer: ObjCMethod.Pointer64,
        in machO: MachOFile,
        entryOffset: Int
    ) -> ObjCMethod {
        // Each field may hold a chained fixup (or, in a dyld cache, a value
        // encoded by its slide info) rather than an address.
        func resolve<Value: BinaryInteger>(
            _ value: Value,
            field: PartialKeyPath<ObjCMethod.Pointer64>
        ) -> ResolvedValue? {
            guard value != 0 else { return nil }
            return machO.resolveRebase(
                .init(
                    fieldOffset: entryOffset + MemoryLayout<ObjCMethod.Pointer64>.offset(of: field)!,
                    value: numericCast(value)
                )
            )
        }

        return ObjCMethod(
            name: resolveString(
                in: machO,
                for: resolve(pointer.name, field: \.name)
            ),
            types: resolveString(
                in: machO,
                for: resolve(pointer.types, field: \.types)
            ),
            imp: resolve(pointer.imp, field: \.imp)?.offset ?? 0,
            offset: entryOffset
        )
    }

    private func pointerMethod(
        _ pointer: ObjCMethod.Pointer32,
        in machO: MachOFile,
        entryOffset: Int
    ) -> ObjCMethod {
        // Each field may hold a chained fixup (or, in a dyld cache, a value
        // encoded by its slide info) rather than an address.
        func resolve<Value: BinaryInteger>(
            _ value: Value,
            field: PartialKeyPath<ObjCMethod.Pointer32>
        ) -> ResolvedValue? {
            guard value != 0 else { return nil }
            return machO.resolveRebase(
                .init(
                    fieldOffset: entryOffset + MemoryLayout<ObjCMethod.Pointer32>.offset(of: field)!,
                    value: numericCast(value)
                )
            )
        }

        return ObjCMethod(
            name: resolveString(
                in: machO,
                for: resolve(pointer.name, field: \.name)
            ),
            types: resolveString(
                in: machO,
                for: resolve(pointer.types, field: \.types)
            ),
            imp: resolve(pointer.imp, field: \.imp)?.offset ?? 0,
            offset: entryOffset
        )
    }

    private func indirectMethod(
        _ relativeIndirect: ObjCMethod.RelativeInDirect,
        in machO: MachOFile,
        fileHandle: MachOFile.File,
        entryOffset: UInt64,
        fileOffset: UInt64
    ) -> ObjCMethod {
        // Relative offsets are measured in the VM address space, but in a
        // Mach-O file, a segment's file offset can differ from its VM offset.
        // Convert each relative offset into the displacement between the
        // positions of the field and its target, and apply that instead.
        func displacement<Offset: BinaryInteger>(
            _ relative: Offset,
            fieldOffset: UInt64
        ) -> Int64? {
            let field = entryOffset + fieldOffset
            guard let relative = Int64(exactly: relative),
                  let target = machO.fileOffset(from: field, addingVMOffset: relative),
                  let target = Int64(exactly: target),
                  let field = Int64(exactly: field) else {
                return nil
            }
            return target - field
        }

        let nameDisplacement = displacement(
            relativeIndirect.name.offset,
            fieldOffset: 0
        )
        let namePointerOffset = nameDisplacement.flatMap {
            resolvedOffset(base: fileOffset, relative: $0)
        } ?? 0
        let rawNameAddress: UInt64 = if machO.is64Bit {
            (try? fileHandle.read(
                offset: numericCast(namePointerOffset),
                as: UInt64.self
            )) ?? 0
        } else {
            numericCast((try? fileHandle.read(
                offset: numericCast(namePointerOffset),
                as: UInt32.self
            )) ?? 0)
        }
        // The selector reference may hold a chained fixup rather than an address.
        let name: ResolvedValue? = if rawNameAddress != 0,
           let selectorRefOffset = nameDisplacement.flatMap({
               resolvedOffset(base: entryOffset, relative: $0)
           }) {
            machO.resolveRebase(
                .init(fieldOffset: numericCast(selectorRefOffset), value: rawNameAddress)
            )
        } else {
            nil
        }
        let types = displacement(
            relativeIndirect.types.offset,
            fieldOffset: 4
        ).flatMap {
            resolvedOffset(base: fileOffset, relative: $0, adjustment: 4)
        } ?? 0

        let imp: UInt64 = if relativeIndirect.imp.isNull {
            0
        } else {
            displacement(
                relativeIndirect.imp.offset,
                fieldOffset: 8
            ).flatMap {
                resolvedOffset(base: entryOffset, relative: $0, adjustment: 8)
            } ?? 0
        }

        return ObjCMethod(
            name: resolveString(
                in: machO,
                for: name
            ),
            types: fileHandle.readString(
                offset: numericCast(types)
            ) ?? "",
            imp: imp,
            offset: numericCast(entryOffset)
        )
    }

    private func directMethod(
        _ relativeDirect: ObjCMethod.RelativeDirect,
        in machO: MachOFile,
        entryOffset: UInt64,
        nameBaseOffset: UInt64,
        typeBaseOffset: UInt64?
    ) -> ObjCMethod {
        let nameOffset = resolvedOffset(
            base: nameBaseOffset,
            relative: relativeDirect.name.offset
        ) ?? 0

        let typesOffset: UInt64
        if let typeBaseOffset {
            typesOffset = resolvedOffset(
                base: typeBaseOffset,
                relative: relativeDirect.types.offset
            ) ?? 0
        } else {
            typesOffset = resolvedOffset(
                base: entryOffset,
                relative: relativeDirect.types.offset,
                adjustment: 4
            ) ?? 0
        }

        let imp: UInt64 = if relativeDirect.imp.isNull {
            0
        } else {
            resolvedOffset(
                base: entryOffset,
                relative: relativeDirect.imp.offset,
                adjustment: 8
            ) ?? 0
        }

        return ObjCMethod(
            name: resolveString(
                in: machO,
                forOffset: nameOffset
            ),
            types: resolveString(
                in: machO,
                forOffset: typesOffset
            ),
            imp: imp,
            offset: numericCast(entryOffset)
        )
    }
}

extension ObjCMethodList {
    private func entryOffset(at index: Int, entrySize: Int) -> Int {
        offset + MemoryLayout<Header>.size + entrySize * index
    }

    private func resolvedOffset<Offset: BinaryInteger>(
        base: UInt64,
        relative: Offset,
        adjustment: UInt64 = 0
    ) -> UInt64? {
        guard let base = Int64(exactly: base),
              let relative = Int64(exactly: relative),
              let adjustment = Int64(exactly: adjustment) else {
            return nil
        }
        let resolved = base + relative + adjustment
        guard resolved >= 0 else {
            return nil
        }
        return UInt64(resolved)
    }

    private func resolveString(
        in machO: MachOFile,
        for resolved: ResolvedValue?
    ) -> String {
        guard let resolved,
              let (fileHandle, fileOffset) = machO.fileHandleAndOffset(forResolvedValue: resolved) else {
            return ""
        }
        return fileHandle.readString(offset: fileOffset) ?? ""
    }

    private func resolveString(
        in machO: MachOFile,
        forOffset offset: UInt64
    ) -> String {
        guard let (fileHandle, fileOffset) = machO.fileHandleAndOffset(forOffset: offset) else {
            return ""
        }
        return fileHandle.readString(offset: fileOffset) ?? ""
    }
}
