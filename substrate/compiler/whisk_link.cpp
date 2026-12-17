// whisk_link.cpp — code that is compiled in the module: from LLVM's object to functions
// that can be called.
//
// LLVM's WebAssembly backend writes a relocatable object. That is a wasm module already:
// one that imports its memory, its function table, the stack pointer and every function
// it does not define, and that lists the places in its code and data which hold an
// address (the "linking" and "reloc" sections). Natively such an object goes to a linker
// (lld), which merges it with others. Here it stays a module of its own, and all that is
// left of linking is what `emit` does:
//
//   * its data gets memory, and its functions get slots at the end of the function
//     table, which is what the address of a wasm function is;
//   * every listed place is given its address: of this object's own data and functions,
//     or of what Julia's JIT finds for a name (the runtime, code compiled earlier);
//   * the module is written again without the sections of a linker, with a table
//     initializer that puts its functions into their slots, and the host instantiates it
//     next to the running module (`whisk.load`, js/whisk.mjs), sharing memory, table and
//     stack pointer.
//
// A wasm module gets the functions it imports when it is instantiated, and two
// functions that call each other can be in two objects. So no call of compiled code
// from compiled code is an import: `whisk_prepare_module` makes it a call through the
// table, from a slot that only has to be reserved when the caller is loaded. Calls of
// the runtime stay direct.
#include "whisk_link.h"
#include "passes.h"

#include <llvm/ADT/DenseSet.h>
#include <llvm/ADT/StringMap.h>
#include <llvm/BinaryFormat/Wasm.h>
#include <llvm/IR/Instructions.h>
#include <llvm/Object/Archive.h>
#include <llvm/Object/Wasm.h>
#include <llvm/Support/MemoryBuffer.h>
#include <llvm/Support/Endian.h>
#include <llvm/Support/LEB128.h>
#include <llvm/Support/raw_ostream.h>
#include <cstdint>
#include <cstdlib>
#include <cstring>

extern "C" {
#include "whisk_host.h"
#include "whisk_symbols.h"

// The host adds `count` slots to the function table and returns the index of the first.
WHISK_IMPORT("reserve") uint64_t whisk_host_reserve(uint64_t count);
// The host instantiates the module of `length` bytes at `module`. `functions[i]` is the
// place in the table of what its i-th function import names. Returns 0, or 1 after
// reporting why the module could not be loaded.
WHISK_IMPORT("load") int32_t whisk_host_load(const uint8_t *module, size_t length, const uint64_t *functions, size_t count);
}

// tells the runtime that code without a compiled version is compiled, not interpreted
// (src/whisk_interpreter.c)
extern "C" const char whisk_has_compiler = 1;

using namespace llvm;

namespace {

using Bytes = SmallVector<uint8_t, 0>;

void put_unsigned(Bytes &out, uint64_t value)
{
    uint8_t encoded[10];
    out.append(encoded, encoded + encodeULEB128(value, encoded));
}

void put_signed(Bytes &out, int64_t value)
{
    uint8_t encoded[10];
    out.append(encoded, encoded + encodeSLEB128(value, encoded));
}

void put_name(Bytes &out, StringRef name)
{
    put_unsigned(out, name.size());
    out.append(name.bytes_begin(), name.bytes_end());
}

void put_section(Bytes &out, uint8_t id, ArrayRef<uint8_t> content)
{
    out.push_back(id);
    put_unsigned(out, content.size());
    out.append(content.begin(), content.end());
}

// What a relocation asks for, by its type: nothing (an index into one of the module's
// own lists, which stay as they are), the place of a function in the table, an address
// in memory, or the distance of an address from the place that holds it (tables of
// relative addresses in data, as LLVM makes them of switch tables and Julia of an
// image's tables).
enum class Fixup { None, Table, Memory, Relative, Unknown };

Fixup fixup_of(uint8_t type)
{
    switch (type) {
    case wasm::R_WASM_FUNCTION_INDEX_LEB:
    case wasm::R_WASM_TYPE_INDEX_LEB:
    case wasm::R_WASM_GLOBAL_INDEX_LEB:
    case wasm::R_WASM_TAG_INDEX_LEB:
    case wasm::R_WASM_TABLE_NUMBER_LEB:
        return Fixup::None;
    case wasm::R_WASM_TABLE_INDEX_SLEB:
    case wasm::R_WASM_TABLE_INDEX_SLEB64:
    case wasm::R_WASM_TABLE_INDEX_I32:
    case wasm::R_WASM_TABLE_INDEX_I64:
        return Fixup::Table;
    case wasm::R_WASM_MEMORY_ADDR_LEB:
    case wasm::R_WASM_MEMORY_ADDR_LEB64:
    case wasm::R_WASM_MEMORY_ADDR_SLEB:
    case wasm::R_WASM_MEMORY_ADDR_SLEB64:
    case wasm::R_WASM_MEMORY_ADDR_I32:
    case wasm::R_WASM_MEMORY_ADDR_I64:
        return Fixup::Memory;
    case wasm::R_WASM_MEMORY_ADDR_LOCREL_I32:
        return Fixup::Relative;
    default:
        return Fixup::Unknown;
    }
}

// Write `value` at `place` in the encoding the relocation type stands for. The numbers
// in code are padded to their full length, so that any value fits.
void write_fixup(uint8_t *place, uint8_t type, uint64_t value)
{
    switch (type) {
    case wasm::R_WASM_TABLE_INDEX_SLEB:
    case wasm::R_WASM_MEMORY_ADDR_SLEB:
        encodeSLEB128(int32_t(value), place, 5);
        break;
    case wasm::R_WASM_MEMORY_ADDR_LEB:
        encodeULEB128(uint32_t(value), place, 5);
        break;
    case wasm::R_WASM_TABLE_INDEX_SLEB64:
    case wasm::R_WASM_MEMORY_ADDR_SLEB64:
        encodeSLEB128(int64_t(value), place, 10);
        break;
    case wasm::R_WASM_MEMORY_ADDR_LEB64:
        encodeULEB128(value, place, 10);
        break;
    case wasm::R_WASM_TABLE_INDEX_I32:
    case wasm::R_WASM_MEMORY_ADDR_I32:
    case wasm::R_WASM_MEMORY_ADDR_LOCREL_I32:
        support::endian::write32le(place, uint32_t(value));
        break;
    case wasm::R_WASM_TABLE_INDEX_I64:
    case wasm::R_WASM_MEMORY_ADDR_I64:
        support::endian::write64le(place, value);
        break;
    }
}

Error link_error(const Twine &message)
{
    return make_error<StringError>("code compiled at run time cannot be loaded: " + message, inconvertibleErrorCode());
}

// An object, where its data is in memory and its functions are in the table.
struct Placement {
    const object::WasmObjectFile &object;
    std::vector<const object::WasmSymbol*> symbols;
    // the address of every symbol: of a function its slot in the table, of data its
    // place in memory; 0 for the other kinds
    std::vector<uint64_t> addresses;
    // the memory of the data segments, and where each of them begins in it
    uint8_t *data = nullptr;
    uint64_t data_size = 0;
    std::vector<uint64_t> segment_offsets;
    // the functions that get a slot, by their index in the module, in the order of the slots
    std::vector<uint32_t> table_functions;
    uint64_t first_slot = 0;

    Placement(const object::WasmObjectFile &object) : object(object)
    {
        for (const object::SymbolRef &symbol : object.symbols())
            symbols.push_back(&object.getWasmSymbol(symbol));
        addresses.assign(symbols.size(), 0);
        place_data();
        place_functions();
    }

    void place_data()
    {
        uint64_t alignment = 16;
        for (const object::WasmSegment &segment : object.dataSegments()) {
            uint64_t segment_alignment = uint64_t(1) << segment.Data.Alignment;
            data_size = alignTo(data_size, segment_alignment);
            segment_offsets.push_back(data_size);
            data_size += segment.Data.Content.size();
            alignment = std::max(alignment, segment_alignment);
        }
        if (data_size == 0)
            return;
        // never given back: compiled code is never unloaded
        data = (uint8_t*)aligned_alloc(alignment, alignTo(data_size, alignment));
        if (data == nullptr)
            report_fatal_error("out of memory for the data of compiled code");
        size_t index = 0;
        for (const object::WasmSegment &segment : object.dataSegments())
            memcpy(data + segment_offsets[index++], segment.Data.Content.data(), segment.Data.Content.size());
        for (size_t i = 0; i < symbols.size(); i++) {
            const object::WasmSymbol &symbol = *symbols[i];
            if (symbol.isTypeData() && symbol.isDefined())
                addresses[i] = uint64_t(uintptr_t(data)) + segment_offsets[symbol.Info.DataRef.Segment] + symbol.Info.DataRef.Offset;
        }
    }

    void place_functions()
    {
        for (size_t i = 0; i < symbols.size(); i++) {
            const object::WasmSymbol &symbol = *symbols[i];
            if (symbol.isTypeFunction() && symbol.isDefined()) {
                addresses[i] = table_functions.size();
                table_functions.push_back(symbol.Info.ElementIndex);
            }
        }
        if (table_functions.empty())
            return;
        first_slot = whisk_host_reserve(table_functions.size());
        for (size_t i = 0; i < symbols.size(); i++) {
            if (symbols[i]->isTypeFunction() && symbols[i]->isDefined())
                addresses[i] += first_slot;
        }
    }

    bool is_external(size_t index) const
    {
        const object::WasmSymbol &symbol = *symbols[index];
        return symbol.isUndefined() && (symbol.isTypeFunction() || symbol.isTypeData());
    }

    // Where the byte at `offset` of the data section's content is in memory.
    uint8_t *data_place(uint64_t offset) const
    {
        ArrayRef<object::WasmSegment> segments = object.dataSegments();
        for (size_t i = 0; i < segments.size(); i++) {
            uint64_t begin = segments[i].SectionOffset;
            if (offset >= begin && offset < begin + segments[i].Data.Content.size())
                return data + segment_offsets[i] + (offset - begin);
        }
        return nullptr;
    }

    // Give the places a section's relocations list their addresses; `place_of` finds a
    // place from its offset in the section.
    Error relocate(const object::WasmSection &section, function_ref<uint8_t*(uint64_t)> place_of) const
    {
        for (const wasm::WasmRelocation &relocation : section.Relocations) {
            Fixup fixup = fixup_of(relocation.Type);
            if (fixup == Fixup::None)
                continue;
            if (fixup == Fixup::Unknown)
                return link_error("relocation type " + Twine(unsigned(relocation.Type)) + " is not supported");
            uint8_t *place = place_of(relocation.Offset);
            if (place == nullptr)
                return link_error("a relocation is outside of its section");
            uint64_t value = addresses[relocation.Index];
            if (fixup == Fixup::Memory || fixup == Fixup::Relative)
                value += uint64_t(relocation.Addend);
            // (relative addresses are only in data, where the place is where it stays)
            if (fixup == Fixup::Relative)
                value -= uint64_t(uintptr_t(place));
            write_fixup(place, relocation.Type, value);
        }
        return Error::success();
    }
};

// Whether the function table is indexed with 64-bit numbers: for wasm64 it is from
// LLVM 19 on. (Function pointers are 64 bits wide either way.)
static const bool WIDE_TABLE = LLVM_VERSION_MAJOR >= 19;

// The import section with what the object leaves to a linker added.
//
// The function table: an object that calls nothing through the table does not import
// it, and the initializer of the table needs it.
//
// The tags of exceptions: the backend defines the tag of the exception that longjmp is
// made of in every object that catches it, for a linker to make one of them all. Here
// the one tag is that of the running module, so each tag the object defines becomes an
// import, in their order; with no other tag imports, that leaves their indices as they
// are.
Bytes linked_imports(const Placement &placement, ArrayRef<uint8_t> imports)
{
    const object::WasmObjectFile &object = placement.object;
    bool add_table = object.getNumImportedTables() == 0 && !placement.table_functions.empty();
    ArrayRef<wasm::WasmTag> tags = object.tags();
    unsigned length;
    uint64_t count = decodeULEB128(imports.data(), &length);
    Bytes content;
    put_unsigned(content, count + add_table + tags.size());
    content.append(imports.begin() + length, imports.end());
    if (add_table) {
        put_name(content, "env");
        put_name(content, "__indirect_function_table");
        content.push_back(wasm::WASM_EXTERNAL_TABLE);
        content.push_back(wasm::WASM_TYPE_FUNCREF);
        content.push_back(WIDE_TABLE ? wasm::WASM_LIMITS_FLAG_IS_64 : wasm::WASM_LIMITS_FLAG_NONE);
        put_unsigned(content, 0);
    }
    for (const wasm::WasmTag &tag : tags) {
        put_name(content, "env");
        put_name(content, tag.SymbolName);
        content.push_back(wasm::WASM_EXTERNAL_TAG);
        content.push_back(0);                           // the kind of tag: an exception
        put_unsigned(content, tag.SigIndex);
    }
    return content;
}

// The section that puts the object's functions into their slots when it is instantiated.
Bytes table_initializer(const Placement &placement)
{
    Bytes content;
    put_unsigned(content, 1);                           // one segment
    put_unsigned(content, 0);                           // of table 0, active, a list of functions
    if (WIDE_TABLE) {                                   // from this index on
        content.push_back(wasm::WASM_OPCODE_I64_CONST);
        put_signed(content, int64_t(placement.first_slot));
    }
    else {
        content.push_back(wasm::WASM_OPCODE_I32_CONST);
        put_signed(content, int32_t(placement.first_slot));
    }
    content.push_back(wasm::WASM_OPCODE_END);
    put_unsigned(content, placement.table_functions.size());
    for (uint32_t function : placement.table_functions)
        put_unsigned(content, function);
    return content;
}

// The names of the object's functions, as the section engines and their tools read them
// from: what a stack trace or a profile of the page shows for compiled Julia code.
Bytes function_names(const Placement &placement)
{
    Bytes names;
    uint64_t count = 0;
    for (const object::WasmSymbol *symbol : placement.symbols) {
        if (!symbol->isTypeFunction())
            continue;
        put_unsigned(names, symbol->Info.ElementIndex);
        put_name(names, symbol->Info.Name);
        count++;
    }
    Bytes list;
    put_unsigned(list, count);
    list.append(names.begin(), names.end());
    Bytes content;
    put_name(content, "name");
    content.push_back(wasm::WASM_NAMES_FUNCTION);
    put_unsigned(content, list.size());
    content.append(list.begin(), list.end());
    return content;
}

// The object as a module that can be instantiated: without what only a linker reads,
// its code relocated, its data left out (it is in memory already).
Expected<Bytes> loadable_module(const Placement &placement)
{
    const object::WasmObjectFile &object = placement.object;
    Bytes module;
    const uint8_t header[] = {0x00, 'a', 's', 'm', 0x01, 0x00, 0x00, 0x00};
    module.append(std::begin(header), std::end(header));
    for (const object::SectionRef &reference : object.sections()) {
        const object::WasmSection &section = object.getWasmSection(reference);
        switch (section.Type) {
        case wasm::WASM_SEC_CUSTOM:      // for linkers and debuggers
        case wasm::WASM_SEC_ELEM:        // the object's own numbering of its functions
        case wasm::WASM_SEC_DATACOUNT:
            break;
        case wasm::WASM_SEC_DATA:
            if (Error error = placement.relocate(section, [&](uint64_t offset) { return placement.data_place(offset); }))
                return std::move(error);
            break;
        case wasm::WASM_SEC_IMPORT:
            put_section(module, wasm::WASM_SEC_IMPORT, linked_imports(placement, section.Content));
            break;
        case wasm::WASM_SEC_TAG:         // imported instead, see linked_imports
            if (object.getNumImportedTags() != 0)
                return link_error("it both imports and defines tags of exceptions");
            break;
        case wasm::WASM_SEC_CODE: {
            if (!placement.table_functions.empty())
                put_section(module, wasm::WASM_SEC_ELEM, table_initializer(placement));
            Bytes code(section.Content.begin(), section.Content.end());
            if (Error error = placement.relocate(section, [&](uint64_t offset) { return offset < code.size() ? code.data() + offset : nullptr; }))
                return std::move(error);
            put_section(module, wasm::WASM_SEC_CODE, code);
            break;
        }
        default:
            put_section(module, uint8_t(section.Type), section.Content);
        }
    }
    put_section(module, wasm::WASM_SEC_CUSTOM, function_names(placement));
    return std::move(module);
}

} // namespace

// What an object defines, for the JIT's table of symbols. LLVM's reading of an object
// file in a format it has no JIT linker for gives none of its symbols the mark of one
// that other objects (and Julia, which looks its functions up by name) may refer to: a
// wasm symbol is that unless it is local or hidden.
Error WhiskLinkLayer::add(orc::ResourceTrackerSP RT, std::unique_ptr<MemoryBuffer> O, orc::MaterializationUnit::Interface I)
{
    auto parsed = object::ObjectFile::createObjectFile(O->getMemBufferRef());
    if (!parsed)
        return parsed.takeError();
    auto *object = dyn_cast<object::WasmObjectFile>(parsed->get());
    if (object == nullptr)
        return link_error("it is not a wasm object");
    orc::ExecutionSession &ES = getExecutionSession();
    orc::SymbolFlagsMap symbols;
    for (const object::SymbolRef &reference : object->symbols()) {
        const object::WasmSymbol &symbol = object->getWasmSymbol(reference);
        if (symbol.isUndefined() || symbol.isBindingLocal() || !(symbol.isTypeFunction() || symbol.isTypeData()))
            continue;
        JITSymbolFlags flags = JITSymbolFlags::None;
        if (!symbol.isHidden())
            flags |= JITSymbolFlags::Exported;
        if (symbol.isBindingWeak())
            flags |= JITSymbolFlags::Weak;
        if (symbol.isTypeFunction())
            flags |= JITSymbolFlags::Callable;
        symbols[ES.intern(symbol.Info.Name)] = flags;
    }
    return orc::ObjectLayer::add(std::move(RT), std::move(O), orc::MaterializationUnit::Interface(std::move(symbols), std::move(I.InitSymbol)));
}

void WhiskLinkLayer::emit(std::unique_ptr<orc::MaterializationResponsibility> R, std::unique_ptr<MemoryBuffer> O)
{
    orc::ExecutionSession &ES = getExecutionSession();
    auto fail = [&](Error error) {
        ES.reportError(std::move(error));
        R->failMaterialization();
    };
    auto parsed = object::ObjectFile::createObjectFile(O->getMemBufferRef());
    if (!parsed)
        return fail(parsed.takeError());
    auto *object = dyn_cast<object::WasmObjectFile>(parsed->get());
    if (object == nullptr)
        return fail(link_error("it is not a wasm object"));
    Placement placement(*object);

    // What this object defines has its address now. Saying so before asking for the
    // addresses of others is what lets two objects refer to each other.
    StringMap<uint64_t> defined;
    for (size_t i = 0; i < placement.symbols.size(); i++) {
        const object::WasmSymbol &symbol = *placement.symbols[i];
        if (symbol.isDefined() && !symbol.isBindingLocal() && (symbol.isTypeFunction() || symbol.isTypeData()))
            defined[symbol.Info.Name] = placement.addresses[i];
    }
    orc::SymbolMap resolved;
    for (auto &[name, flags] : R->getSymbols()) {
        auto found = defined.find(*name);
        if (found == defined.end())
            return fail(link_error("the object does not define " + *name));
        resolved[name] = {orc::ExecutorAddr(found->second), flags};
    }
    if (Error error = R->notifyResolved(resolved))
        return fail(std::move(error));

    // the addresses of what it refers to: the runtime's functions and data, and code
    // compiled before or, on behalf of this lookup, right now
    orc::SymbolLookupSet wanted;
    DenseSet<orc::SymbolStringPtr> asked;
    for (size_t i = 0; i < placement.symbols.size(); i++) {
        if (!placement.is_external(i))
            continue;
        orc::SymbolStringPtr name = ES.intern(placement.symbols[i]->Info.Name);
        if (asked.insert(name).second)
            wanted.add(name, placement.symbols[i]->isBindingWeak() ? orc::SymbolLookupFlags::WeaklyReferencedSymbol
                                                                    : orc::SymbolLookupFlags::RequiredSymbol);
    }
    if (!wanted.empty()) {
        orc::JITDylibSearchOrder order;
        R->getTargetJITDylib().withLinkOrderDo([&](const orc::JITDylibSearchOrder &link_order) { order = link_order; });
        auto found = whisk_lookup(ES, order, std::move(wanted), orc::SymbolState::Resolved);
        if (!found)
            return fail(found.takeError());
        for (size_t i = 0; i < placement.symbols.size(); i++) {
            if (!placement.is_external(i))
                continue;
            auto entry = found->find(ES.intern(placement.symbols[i]->Info.Name));
            if (entry != found->end())
                placement.addresses[i] = entry->second.getAddress().getValue();
        }
    }

    auto module = loadable_module(placement);
    if (!module)
        return fail(module.takeError());
    std::vector<uint64_t> imported(object->getNumImportedFunctions(), 0);
    for (size_t i = 0; i < placement.symbols.size(); i++) {
        const object::WasmSymbol &symbol = *placement.symbols[i];
        if (symbol.isTypeFunction() && symbol.isUndefined() && symbol.Info.ElementIndex < imported.size())
            imported[symbol.Info.ElementIndex] = placement.addresses[i];
    }
    if (whisk_host_load(module->data(), module->size(), imported.data(), imported.size()) != 0)
        return fail(link_error("the host could not instantiate it"));
    bytes += module->size() + placement.data_size;
#if LLVM_VERSION_MAJOR >= 19
    // (no dependencies to name: what this object refers to was at least resolved, and
    // on one thread it is loaded before anyone calls into this object)
    if (Error error = R->notifyEmitted({}))
        return fail(std::move(error));
#else
    if (Error error = R->notifyEmitted())
        return fail(std::move(error));
#endif
}

// --- package images written in the module --------------------------------------------
// Julia in a module writes a package image (`--output-o`, aotcompile.cpp) as an archive
// of objects: its code ("text#0.o"), its tables ("metadata.o") and its data
// ("sysimg.o"). Natively a linker makes a shared library of them. Here each becomes a
// module of its own, as code of the JIT does, and what they refer to is found by name:
// in each other, else in the runtime. An object is loaded after the objects whose
// functions it imports, which have to be in their slots when it is instantiated.
extern "C" int whisk_load_image(const char *path, const char *const *names, void **addresses, size_t count)
{
    auto fail = [&](const Twine &message) {
        errs() << "the package image " << path << " cannot be loaded: " << message << "\n";
        return 1;
    };
    auto buffer = MemoryBuffer::getFile(path);
    if (!buffer)
        return fail(buffer.getError().message());
    auto archive = object::Archive::create((*buffer)->getMemBufferRef());
    if (!archive)
        return fail(toString(archive.takeError()));
    std::vector<MemoryBufferRef> members;
    Error error = Error::success();
    for (const object::Archive::Child &child : (*archive)->children(error)) {
        auto member = child.getMemoryBufferRef();
        if (!member) {
            consumeError(std::move(error));
            return fail(toString(member.takeError()));
        }
        members.push_back(*member);
    }
    if (error)
        return fail(toString(std::move(error)));
    std::vector<std::unique_ptr<object::ObjectFile>> objects;
    std::vector<std::unique_ptr<Placement>> placements;
    for (MemoryBufferRef member : members) {
        auto parsed = object::ObjectFile::createObjectFile(member);
        if (!parsed)
            return fail(toString(parsed.takeError()));
        auto *object = dyn_cast<object::WasmObjectFile>(parsed->get());
        if (object == nullptr)
            return fail(member.getBufferIdentifier() + " is not a wasm object");
        placements.push_back(std::make_unique<Placement>(*object));
        objects.push_back(std::move(*parsed));
    }

    // what the objects define, and which of them defines it
    StringMap<std::pair<uint64_t, size_t>> defined;
    for (size_t p = 0; p < placements.size(); p++) {
        const Placement &placement = *placements[p];
        for (size_t i = 0; i < placement.symbols.size(); i++) {
            const object::WasmSymbol &symbol = *placement.symbols[i];
            if (symbol.isDefined() && !symbol.isBindingLocal() && (symbol.isTypeFunction() || symbol.isTypeData()))
                defined.try_emplace(symbol.Info.Name, placement.addresses[i], p);
        }
    }
    // What they refer to, and which objects' functions each one calls. A function of
    // another object that is only referred to by its address (a slot that
    // `whisk_prepare_module` made for a call, an entry of an image's tables) is an import
    // as well; the host gives an import whose slot is still empty a stand-in, which is
    // never called. One that is called directly has to be loaded first.
    std::vector<DenseSet<size_t>> imports_from(placements.size());
    for (size_t p = 0; p < placements.size(); p++) {
        Placement &placement = *placements[p];
        DenseSet<uint32_t> called;
        for (const object::SectionRef &reference : placement.object.sections()) {
            for (const wasm::WasmRelocation &relocation : placement.object.getWasmSection(reference).Relocations) {
                if (relocation.Type == wasm::R_WASM_FUNCTION_INDEX_LEB || relocation.Type == wasm::R_WASM_FUNCTION_INDEX_I32)
                    called.insert(relocation.Index);
            }
        }
        for (size_t i = 0; i < placement.symbols.size(); i++) {
            if (!placement.is_external(i))
                continue;
            const object::WasmSymbol &symbol = *placement.symbols[i];
            auto found = defined.find(symbol.Info.Name);
            if (found != defined.end()) {
                placement.addresses[i] = found->second.first;
                if (symbol.isTypeFunction() && found->second.second != p && called.contains(i))
                    imports_from[p].insert(found->second.second);
            }
            else if (const whisk_symbol_t *runtime = whisk_find_symbol(symbol.Info.Name.str().c_str())) {
                placement.addresses[i] = uint64_t(uintptr_t(runtime->address));
            }
            else if (!symbol.isBindingWeak()) {
                return fail("it refers to " + symbol.Info.Name + ", which is not part of this module");
            }
        }
    }
    std::vector<bool> loaded(placements.size(), false);
    for (size_t round = 0; round < placements.size(); round++) {
        for (size_t p = 0; p < placements.size(); p++) {
            if (loaded[p] || any_of(imports_from[p], [&](size_t other) { return !loaded[other]; }))
                continue;
            const Placement &placement = *placements[p];
            auto module = loadable_module(placement);
            if (!module)
                return fail(toString(module.takeError()));
            std::vector<uint64_t> imported(placement.object.getNumImportedFunctions(), 0);
            for (size_t i = 0; i < placement.symbols.size(); i++) {
                const object::WasmSymbol &symbol = *placement.symbols[i];
                if (symbol.isTypeFunction() && symbol.isUndefined() && symbol.Info.ElementIndex < imported.size())
                    imported[symbol.Info.ElementIndex] = placement.addresses[i];
            }
            if (whisk_host_load(module->data(), module->size(), imported.data(), imported.size()) != 0)
                return fail("the host could not instantiate " + objects[p]->getFileName());
            loaded[p] = true;
        }
    }
    if (any_of(loaded, [](bool done) { return !done; }))
        return fail("its objects call functions of each other in a cycle");
    for (size_t k = 0; k < count; k++) {
        auto found = defined.find(names[k]);
        addresses[k] = found == defined.end() ? nullptr : (void*)uintptr_t(found->second.first);
    }
    return 0;
}

// Call what another object defines through the function table. `callee.address` holds
// the callee's slot, which the loader fills in like any address in data; the runtime's
// own functions are in place before any code is compiled and stay direct calls.
static void call_through_table(Module &M)
{
    PointerType *pointer = PointerType::get(M.getContext(), M.getDataLayout().getProgramAddressSpace());
    for (Function &callee : M) {
        if (!callee.isDeclaration() || callee.isIntrinsic() || whisk_find_symbol(callee.getName().str().c_str()) != nullptr)
            continue;
        // no functions: the backend makes wasm exception handling of calls of them
        if (callee.getName() == "setjmp" || callee.getName() == "longjmp")
            continue;
        GlobalVariable *slot = nullptr;
        for (Use &use : make_early_inc_range(callee.uses())) {
            auto *call = dyn_cast<CallBase>(use.getUser());
            if (call == nullptr || !call->isCallee(&use))
                continue;
            if (slot == nullptr)
                slot = new GlobalVariable(M, pointer, false, GlobalValue::PrivateLinkage, &callee, callee.getName() + ".address");
            call->setCalledOperand(new LoadInst(pointer, slot, "", call));
        }
    }
}

// Freeze `Float16` values as `Float32`: LLVM 18's WebAssembly backend cannot select a
// `freeze` of a `half` (it stops with "Do not know how to promote this operator's
// result"). Widening and narrowing again is exact for every Float16 value. Whisk does
// the same when it builds a module (`freeze_float16!`, src/passes.jl).
static void freeze_float16(Module &M)
{
    for (Function &F : M) {
        for (BasicBlock &block : F) {
            for (Instruction &instruction : make_early_inc_range(block)) {
                auto *freeze = dyn_cast<FreezeInst>(&instruction);
                if (freeze == nullptr || !freeze->getType()->getScalarType()->isHalfTy())
                    continue;
                Type *narrow = freeze->getType();
                Type *wide = Type::getFloatTy(M.getContext());
                if (auto *vector = dyn_cast<VectorType>(narrow))
                    wide = VectorType::get(wide, vector->getElementCount());
                auto *widened = CastInst::Create(Instruction::FPExt, freeze->getOperand(0), wide, "", freeze);
                auto *frozen = new FreezeInst(widened, "", freeze);
                freeze->replaceAllUsesWith(CastInst::Create(Instruction::FPTrunc, frozen, narrow, "", freeze));
                freeze->eraseFromParent();
            }
        }
    }
}

void whisk_prepare_module(Module &M)
{
    // Like the ahead-of-time build, lower host pointers after Julia's GC passes.
    // Host helpers for GPU packages can still contain casts between address spaces.
    ModuleAnalysisManager analyses;
    RemoveAddrspacesPass().run(M, analyses);
#if LLVM_VERSION_MAJOR < 19
    freeze_float16(M);
#endif
    whisk_fit_foreign_calls(M);
    call_through_table(M);
    // for whoever works on the compiler: the code as the backend gets it
    if (getenv("JULIA_DEBUG_COMPILED_IR") != nullptr)
        errs() << M;
}
