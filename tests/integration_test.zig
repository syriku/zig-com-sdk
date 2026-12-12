const std = @import("std");
const com = @import("com");

//======================================================================================================================
// 1. Exact API Walkthrough from Design Discussion
//======================================================================================================================
pub const IValue = com.Interface(
    "094d70d6-5202-44b8-abb8-43860da5aca2",
    com.IUnknown,
    .{
        .GetValue = fn (*i32) com.HRESULT,
        .SetValue = fn (i32) com.HRESULT,
    },
);

//----------------------------------------------------------------------------------------------------------------------
const Value = struct {
    value: i32 = 0,

    pub fn GetValue(self: *@This(), out: *i32) com.HRESULT {
        out.* = self.value;
        return com.S_OK;
    }

    pub fn SetValue(self: *@This(), value: i32) com.HRESULT {
        self.value = value;
        return com.S_OK;
    }
};

//----------------------------------------------------------------------------------------------------------------------
const ValueObject = com.Implement(Value, .{IValue});

//----------------------------------------------------------------------------------------------------------------------
test "1. exact discussion API walkthrough (string & enum-literal call, defer release, zero leaks)" {
    const object = try ValueObject.create(std.testing.allocator, .{
        .value = 123,
    });

    const iface = object.asInterface(IValue);
    defer iface.release();

    try std.testing.expectEqual(@as(u32, 1), object.getRefCount());

    var value: i32 = undefined;
    try std.testing.expectEqual(com.S_OK, iface.call("GetValue", .{&value}));
    try std.testing.expectEqual(@as(i32, 123), value);

    try std.testing.expectEqual(com.S_OK, iface.call("SetValue", .{456}));
    try std.testing.expectEqual(com.S_OK, iface.call(.GetValue, .{&value}));
    try std.testing.expectEqual(@as(i32, 456), value);

    try std.testing.expectEqual(com.S_OK, iface.call(.SetValue, .{789}));
    const method_tag: IValue.MethodEnum = .GetValue;
    try std.testing.expectEqual(com.S_OK, iface.call(method_tag, .{&value}));
    try std.testing.expectEqual(@as(i32, 789), value);

    // Also test createInterface convenience constructor and single-type Implement syntax
    const SingleTypeValueObj = com.Implement(Value, IValue);
    const direct_iface = try SingleTypeValueObj.createInterface(
        std.testing.allocator,
        IValue,
        .{ .value = 999 },
    );
    defer direct_iface.release();

    var v2: i32 = 0;
    try com.check(direct_iface.call(.GetValue, .{&v2}));
    try std.testing.expectEqual(@as(i32, 999), v2);
}

//======================================================================================================================
// 2. GUID & HRESULT Integration Checks
//======================================================================================================================
test "2. GUID parsing, formatting, and HRESULT error bridging" {
    const iid_lower = com.GUID.parse("094d70d6-5202-44b8-abb8-43860da5aca2");
    const iid_braced = com.GUID.parse("{094D70D6-5202-44B8-ABB8-43860DA5ACA2}");
    try std.testing.expect(iid_lower.eql(iid_braced));
    try std.testing.expect(iid_lower.eql(IValue.IID));

    var buf: [40]u8 = undefined;
    const str = try std.fmt.bufPrint(&buf, "{f}", .{IValue.IID});
    try std.testing.expectEqualStrings("094d70d6-5202-44b8-abb8-43860da5aca2", str);

    try std.testing.expectError(error.InvalidLength, com.GUID.tryParse("too-short"));
    try std.testing.expectError(
        error.InvalidHexDigit,
        com.GUID.tryParse("094d70d6-5202-44b8-abb8-43860da5aczz"),
    );

    try com.check(com.S_OK);
    try com.check(com.S_FALSE);
    try std.testing.expectError(error.NoInterface, com.check(com.E_NOINTERFACE));
    try std.testing.expectError(error.NullPointer, com.check(com.E_POINTER));
    try std.testing.expectEqual(com.E_POINTER, com.fromError(error.NullPointer));
}

//======================================================================================================================
// 3. Standalone com.VTable & Non-IUnknown Root Interface
//======================================================================================================================
test "3. standalone com.VTable and non-IUnknown root Interface" {
    const IValueVTable = com.VTable(.{
        .GetValue = *const fn (*anyopaque, *i32) callconv(.c) i32,
        .SetValue = *const fn (*anyopaque, i32) callconv(.c) i32,
    });

    try std.testing.expectEqual(2 * @sizeOf(*const anyopaque), @sizeOf(IValueVTable));

    const IRawPlugin = com.Interface(
        "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee",
        null,
        .{
            .Compute = fn (i32, i32) i32,
        },
    );

    const GoodPlugin = struct {
        bias: i32 = 10,

        pub fn Compute(self: *const @This(), a: i32, b: i32) i32 {
            return a + b + self.bias;
        }
    };
    const BadPlugin = struct {};

    comptime {
        com.assertImplements(GoodPlugin, IRawPlugin);
        std.debug.assert(!com.implements(BadPlugin, IRawPlugin));
    }
}

//======================================================================================================================
// 4. Deep Single-Inheritance Hierarchy (IUnknown -> IBase -> IDerived -> ILeaf)
//======================================================================================================================
const IBase = com.Interface(
    "10000000-0000-0000-c000-000000000001",
    com.IUnknown,
    .{
        .GetBaseId = fn (*u32) com.HRESULT,
    },
);

//----------------------------------------------------------------------------------------------------------------------
const IDerived = com.Interface(
    "10000000-0000-0000-c000-000000000002",
    IBase,
    .{
        .GetDerivedScale = fn (*i32) com.HRESULT,
    },
);

//----------------------------------------------------------------------------------------------------------------------
const ILeaf = com.Interface(
    "10000000-0000-0000-c000-000000000003",
    IDerived,
    .{
        .Evaluate = fn (i32, *i32) com.HRESULT,
    },
);

//----------------------------------------------------------------------------------------------------------------------
const HierarchyImpl = struct {
    id: u32 = 77,

    scale: i32 = 4,

    pub fn GetBaseId(self: *const @This(), out: *u32) com.HRESULT {
        out.* = self.id;
        return com.S_OK;
    }

    pub fn GetDerivedScale(self: *const @This(), out: *i32) com.HRESULT {
        out.* = self.scale;
        return com.S_OK;
    }

    pub fn Evaluate(self: *const @This(), x: i32, out: *i32) com.HRESULT {
        out.* = x * self.scale;
        return com.S_OK;
    }
};

//----------------------------------------------------------------------------------------------------------------------
test "4. deep inheritance VTable layout, inherited calls, zero-cost upcast, and QueryInterface chain" {
    // Verify VTable field order: QueryInterface, AddRef, Release, GetBaseId, GetDerivedScale, Evaluate
    const vtbl_fields = @typeInfo(ILeaf.VTable).@"struct".field_names;
    try std.testing.expectEqual(@as(usize, 6), vtbl_fields.len);
    try std.testing.expectEqualStrings("QueryInterface", vtbl_fields[0]);
    try std.testing.expectEqualStrings("AddRef", vtbl_fields[1]);
    try std.testing.expectEqualStrings("Release", vtbl_fields[2]);
    try std.testing.expectEqualStrings("GetBaseId", vtbl_fields[3]);
    try std.testing.expectEqualStrings("GetDerivedScale", vtbl_fields[4]);
    try std.testing.expectEqualStrings("Evaluate", vtbl_fields[5]);

    // Passing redundant ancestors should prune cleanly down to a single `ILeaf` slot!
    const HierarchyObj = com.Implement(HierarchyImpl, .{
        com.IUnknown,
        IBase,
        IDerived,
        ILeaf,
    });
    try std.testing.expectEqual(@as(usize, 1), HierarchyObj.implemented_interfaces.len);
    try std.testing.expect(HierarchyObj.implemented_interfaces[0] == ILeaf);

    const obj = try HierarchyObj.create(std.testing.allocator, .{});
    const leaf = obj.asInterface(ILeaf);
    defer leaf.release();

    // Call inherited methods directly on `ILeaf`
    var id: u32 = 0;
    var scale: i32 = 0;
    var eval_out: i32 = 0;
    try com.check(leaf.call(.GetBaseId, .{&id}));
    try com.check(leaf.call("GetDerivedScale", .{&scale}));
    try com.check(leaf.call(.Evaluate, .{ 11, &eval_out }));
    try std.testing.expectEqual(@as(u32, 77), id);
    try std.testing.expectEqual(@as(i32, 4), scale);
    try std.testing.expectEqual(@as(i32, 44), eval_out);

    // Zero-cost `.as(...)` upcasts do not change refcount or raw pointer
    const as_derived = leaf.as(IDerived);
    const as_base = leaf.as(IBase);
    const as_unk = leaf.as(com.IUnknown);
    try std.testing.expectEqual(leaf.asRaw(), as_derived.asRaw());
    try std.testing.expectEqual(leaf.asRaw(), as_base.asRaw());
    try std.testing.expectEqual(leaf.asRaw(), as_unk.asRaw());
    try std.testing.expectEqual(@as(u32, 1), obj.getRefCount());

    // Dynamic QueryInterface chain: IUnknown -> IBase -> IDerived -> ILeaf -> IUnknown
    const q_unk1 = try leaf.queryInterface(com.IUnknown);
    defer q_unk1.release();
    const q_base = try q_unk1.queryInterface(IBase);
    defer q_base.release();
    const q_derived = try q_base.queryInterface(IDerived);
    defer q_derived.release();
    const q_leaf = try q_derived.queryInterface(ILeaf);
    defer q_leaf.release();
    const q_unk2 = try q_leaf.queryInterface(com.IUnknown);
    defer q_unk2.release();

    try std.testing.expectEqual(@as(u32, 6), obj.getRefCount());
    try std.testing.expectEqual(q_unk1.asRaw(), q_unk2.asRaw());
}

//======================================================================================================================
// 5. Multi-Interface COM Object, Slot Offset Recovery, & Strict COM Identity
//======================================================================================================================
const IPersist = com.Interface(
    "20000000-0000-0000-c000-000000000001",
    com.IUnknown,
    .{
        .GetClassID = fn (*com.GUID) com.HRESULT,
        .IsDirty = fn () com.HRESULT,
    },
);

//----------------------------------------------------------------------------------------------------------------------
const IMetrics = com.Interface(
    "20000000-0000-0000-c000-000000000002",
    com.IUnknown,
    .{
        .GetMutationCount = fn () u32,
        .ResetMetrics = fn () void,
    },
);

//----------------------------------------------------------------------------------------------------------------------
const UnimplementedIface = com.Interface(
    "99999999-9999-9999-9999-999999999999",
    com.IUnknown,
    .{
        .Nope = fn () com.HRESULT,
    },
);

//----------------------------------------------------------------------------------------------------------------------
const MultiComponent = struct {
    pub const CLSID = com.GUID.parse("fedcba98-7654-3210-fedc-ba9876543210");

    value: i32 = 0,

    dirty: bool = false,

    mutations: u32 align(32) = 0,

    pub fn GetValue(self: *const @This(), out: *i32) com.HRESULT {
        out.* = self.value;
        return com.S_OK;
    }

    pub fn SetValue(self: *@This(), v: i32) com.HRESULT {
        self.value = v;
        self.dirty = true;
        self.mutations += 1;
        return com.S_OK;
    }

    pub fn GetClassID(_: *const @This(), out_clsid: *com.GUID) com.HRESULT {
        out_clsid.* = CLSID;
        return com.S_OK;
    }

    pub fn IsDirty(self: *const @This()) com.HRESULT {
        return if (self.dirty) com.S_OK else com.S_FALSE;
    }

    pub fn GetMutationCount(self: *const @This()) u32 {
        return self.mutations;
    }

    pub fn ResetMetrics(self: *@This()) void {
        self.mutations = 0;
        self.dirty = false;
    }
};

//----------------------------------------------------------------------------------------------------------------------
const MultiObject = com.Implement(MultiComponent, .{ IValue, IPersist, IMetrics });

//----------------------------------------------------------------------------------------------------------------------
test "over-aligned stack object recovered through a secondary slot" {
    var obj = MultiObject.init(.{ .dirty = true });
    defer obj.release();
    try std.testing.expect(@alignOf(MultiObject) >= 32);
    const persist = try obj.queryInterface(IPersist);
    defer persist.release();
    try std.testing.expectEqual(&obj, MultiObject.fromInterface(IPersist, persist));
    try std.testing.expectEqual(com.S_OK, persist.call(.IsDirty, .{}));
}

//----------------------------------------------------------------------------------------------------------------------
test "tryFromInterface borrows compatible slots and rejects another implementation of the same interface" {
    var multi = MultiObject.init(.{});
    defer multi.release();
    var single = ValueObject.init(.{});
    defer single.release();

    const persist = multi.asInterface(IPersist);
    try std.testing.expectEqual(
        &multi,
        MultiObject.tryFromInterface(IPersist, persist).?,
    );
    try std.testing.expectEqual(
        &multi,
        MultiObject.tryFromInterface(com.IUnknown, persist.as(com.IUnknown)).?,
    );
    try std.testing.expect(
        MultiObject.tryFromInterface(IValue, single.asInterface(IValue)) == null,
    );
    try std.testing.expectEqual(@as(u32, 1), multi.getRefCount());
    try std.testing.expectEqual(@as(u32, 1), single.getRefCount());
}

//----------------------------------------------------------------------------------------------------------------------
test "5. multi-slot COM object offset recovery, strict COM identity, QI errors, and fromInterface" {
    const obj = try MultiObject.create(std.testing.allocator, .{ .value = 10 });
    const val_iface = obj.asInterface(IValue);
    defer val_iface.release();

    // Acquire secondary (slot 1) and tertiary (slot 2) interfaces via QueryInterface
    const persist_iface = try val_iface.queryInterface(IPersist);
    defer persist_iface.release();

    const metrics_iface = try persist_iface.queryInterface(IMetrics);
    defer metrics_iface.release();

    // Slots sit at distinct non-zero struct offsets
    try std.testing.expect(val_iface.asRaw() != persist_iface.asRaw());
    try std.testing.expect(persist_iface.asRaw() != metrics_iface.asRaw());
    try std.testing.expect(val_iface.asRaw() != metrics_iface.asRaw());

    // Verify methods invoked on slot 0, slot 1, and slot 2 all access the exact same `impl`
    try std.testing.expectEqual(com.S_FALSE, persist_iface.call(.IsDirty, .{}));
    try std.testing.expectEqual(@as(u32, 0), metrics_iface.call(.GetMutationCount, .{}));

    try com.check(val_iface.call(.SetValue, .{555}));
    try std.testing.expectEqual(com.S_OK, persist_iface.call(.IsDirty, .{}));
    try std.testing.expectEqual(@as(u32, 1), metrics_iface.call(.GetMutationCount, .{}));

    var clsid: com.GUID = com.GUID.zero;
    try com.check(persist_iface.call(.GetClassID, .{&clsid}));
    try std.testing.expect(clsid.eql(MultiComponent.CLSID));

    metrics_iface.call(.ResetMetrics, .{});
    try std.testing.expectEqual(com.S_FALSE, persist_iface.call(.IsDirty, .{}));
    try std.testing.expectEqual(@as(u32, 0), metrics_iface.call(.GetMutationCount, .{}));

    var cur_val: i32 = 0;
    try com.check(val_iface.call(.GetValue, .{&cur_val}));
    try std.testing.expectEqual(@as(i32, 555), cur_val);

    // STRICT COM IDENTITY RULE: Querying IUnknown from ANY slot must yield identical raw pointers!
    const unk_from_0 = try val_iface.queryInterface(com.IUnknown);
    defer unk_from_0.release();
    const unk_from_1 = try persist_iface.queryInterface(com.IUnknown);
    defer unk_from_1.release();
    const unk_from_2 = try metrics_iface.queryInterface(com.IUnknown);
    defer unk_from_2.release();

    try std.testing.expectEqual(unk_from_0.asRaw(), unk_from_1.asRaw());
    try std.testing.expectEqual(unk_from_1.asRaw(), unk_from_2.asRaw());

    // `fromInterface` recovers `*MultiObject` from every slot AND upcast IUnknown
    try std.testing.expectEqual(obj, MultiObject.fromInterface(IValue, val_iface));
    try std.testing.expectEqual(obj, MultiObject.fromInterface(IPersist, persist_iface));
    try std.testing.expectEqual(obj, MultiObject.fromInterface(IMetrics, metrics_iface));
    try std.testing.expectEqual(obj, MultiObject.fromInterface(com.IUnknown, unk_from_2));
    try std.testing.expectEqual(
        obj,
        MultiObject.fromInterface(com.IUnknown, metrics_iface.as(com.IUnknown)),
    );

    // QueryInterface error cases & null-pointer safety
    try std.testing.expectError(
        error.NoInterface,
        metrics_iface.queryInterface(UnimplementedIface),
    );

    var sentinel_dummy: u8 = 1;
    var raw_out: ?*anyopaque = @ptrCast(&sentinel_dummy);
    try std.testing.expectEqual(
        com.E_NOINTERFACE,
        persist_iface.queryInterfaceRaw(&UnimplementedIface.IID, &raw_out),
    );
    try std.testing.expect(raw_out == null);

    // Null ppvObject -> E_POINTER without crashing
    try std.testing.expectEqual(
        com.E_POINTER,
        persist_iface.queryInterfaceRaw(&IValue.IID, null),
    );

    // Null riid -> sets *ppvObject = null and returns E_POINTER without crashing
    raw_out = @ptrCast(&sentinel_dummy);
    try std.testing.expectEqual(
        com.E_POINTER,
        persist_iface.queryInterfaceRaw(null, &raw_out),
    );
    try std.testing.expect(raw_out == null);
}

//======================================================================================================================
// 6. Thread-Safe Reference Counting, Stack COM Objects, & Impl.deinit Hooks
//======================================================================================================================
test "6a. multi-threaded AddRef/Release stress test frees heap COM object exactly once" {
    const obj = try MultiObject.create(std.testing.allocator, .{ .value = 42 });
    const root_iface = obj.asInterface(IValue);

    const thread_count = 4;
    const iterations = 2500;

    const Worker = struct {
        fn run(base_iface: IValue) void {
            for (0..iterations) |_| {
                base_iface.addRef();
                const p = base_iface.queryInterface(IPersist) catch unreachable;
                var v: i32 = 0;
                _ = base_iface.call(.GetValue, .{&v});
                std.debug.assert(v == 42);
                p.release();
                base_iface.release();
            }
        }
    };

    var threads: [thread_count]std.Thread = undefined;
    for (0..thread_count) |t| {
        threads[t] = try std.Thread.spawn(.{}, Worker.run, .{root_iface});
    }
    for (0..thread_count) |t| {
        threads[t].join();
    }

    try std.testing.expectEqual(@as(u32, 1), obj.getRefCount());
    try std.testing.expectEqual(@as(u32, 0), root_iface.releaseCount());
}

//----------------------------------------------------------------------------------------------------------------------
test "6b. final release calls Impl.deinit with payload-owned resources on heap and stack" {
    const OwnedPayload = struct {
        alloc: std.mem.Allocator,

        buf: []u8,

        cleaned_up: *bool,

        value: i32,

        pub fn GetValue(self: *const @This(), out: *i32) com.HRESULT {
            out.* = self.value;
            return com.S_OK;
        }

        pub fn SetValue(self: *@This(), v: i32) com.HRESULT {
            self.value = v;
            return com.S_OK;
        }

        pub fn deinit(self: *@This()) void {
            self.alloc.free(self.buf);
            self.cleaned_up.* = true;
        }
    };
    const PayloadObj = com.Implement(OwnedPayload, .{IValue});

    var wrapper_storage: [1024]u8 = undefined;
    var wrapper_allocator = std.heap.FixedBufferAllocator.init(&wrapper_storage);
    var heap_cleaned = false;
    const heap_buf = try std.testing.allocator.alloc(u8, 64);
    const heap_iface = try PayloadObj.createInterface(
        wrapper_allocator.allocator(),
        IValue,
        .{
            .alloc = std.testing.allocator,
            .buf = heap_buf,
            .cleaned_up = &heap_cleaned,
            .value = 101,
        },
    );
    const extra_ref = try heap_iface.queryInterface(com.IUnknown);
    heap_iface.release();
    try std.testing.expect(!heap_cleaned);
    extra_ref.release();
    try std.testing.expect(heap_cleaned);

    var stack_cleaned = false;
    const stack_buf = try std.testing.allocator.alloc(u8, 32);
    var stack_obj = PayloadObj.init(.{
        .alloc = std.testing.allocator,
        .buf = stack_buf,
        .cleaned_up = &stack_cleaned,
        .value = 202,
    });
    const stack_iface = stack_obj.asInterface(IValue);
    var sv: i32 = 0;
    try com.check(stack_iface.call(.GetValue, .{&sv}));
    try std.testing.expectEqual(@as(i32, 202), sv);
    try std.testing.expectEqual(@as(u32, 0), stack_iface.releaseCount());
    try std.testing.expect(stack_cleaned);
}

//======================================================================================================================
// 7. Zig Error-Union Bridging & `*const @This()` Receivers
//======================================================================================================================
const IValidatedStore = com.Interface(
    "30000000-0000-0000-c000-000000000001",
    com.IUnknown,
    .{
        .ReadPositive = fn (*i32) com.HRESULT,
        .WritePositive = fn (i32) com.HRESULT,
        .CompareWith = fn (i32) com.HRESULT,
    },
);

//----------------------------------------------------------------------------------------------------------------------
const ValidatedStoreImpl = struct {
    stored: i32 = 10,

    // `*const @This()` receiver + `ComError!void` return bridging
    pub fn ReadPositive(self: *const @This(), out: *i32) com.ComError!void {
        if (self.stored <= 0) return error.Unexpected;
        out.* = self.stored;
    }

    pub fn WritePositive(self: *@This(), v: i32) error{ InvalidArg, CustomRejected }!void {
        if (v < 0) return error.InvalidArg;
        if (v == 0) return error.CustomRejected;
        self.stored = v;
    }

    // `ErrorSet!HRESULT` return bridging (allows returning `S_FALSE` as well as Zig errors)
    pub fn CompareWith(self: *const @This(), candidate: i32) com.ComError!com.HRESULT {
        if (candidate < 0) return error.InvalidArg;
        return if (self.stored == candidate) com.S_OK else com.S_FALSE;
    }
};

//----------------------------------------------------------------------------------------------------------------------
test "7a. Zig ErrorSet!void and ErrorSet!HRESULT bridging with *const @This() receivers" {
    const StoreObj = com.Implement(ValidatedStoreImpl, .{IValidatedStore});
    const store = try StoreObj.createInterface(
        std.testing.allocator,
        IValidatedStore,
        .{ .stored = 25 },
    );
    defer store.release();

    var out: i32 = 0;
    try std.testing.expectEqual(com.S_OK, store.call(.ReadPositive, .{&out}));
    try std.testing.expectEqual(@as(i32, 25), out);

    try std.testing.expectEqual(com.E_INVALIDARG, store.call(.WritePositive, .{-5}));
    try std.testing.expectEqual(com.E_FAIL, store.call(.WritePositive, .{0}));
    try std.testing.expectEqual(com.S_OK, store.call(.WritePositive, .{88}));

    try std.testing.expectEqual(com.S_OK, store.call(.CompareWith, .{88}));
    try std.testing.expectEqual(com.S_FALSE, store.call(.CompareWith, .{89}));
    try std.testing.expectEqual(com.E_INVALIDARG, store.call(.CompareWith, .{-1}));
}

//----------------------------------------------------------------------------------------------------------------------
test "7b. ErrorSet!T writes the last HRESULT output parameter only on success" {
    const IDevice = com.Interface(
        "30000000-0000-0000-c000-000000000002",
        com.IUnknown,
        .{
            .GetWidth = fn (*u32) com.HRESULT,
            .ReadSample = fn (u32, *i32) com.HRESULT,
            .TryReadSample = fn (u32, *i32) com.HRESULT,
        },
    );
    const Device = struct {
        samples: [2]?i32,

        pub fn GetWidth(self: *const @This()) com.ComError!u32 {
            return self.samples.len;
        }

        pub fn ReadSample(self: *const @This(), index: u32) error{ InvalidArg, MissingSample }!i32 {
            if (index >= self.samples.len) return error.InvalidArg;
            return self.samples[index] orelse error.MissingSample;
        }

        pub fn TryReadSample(self: *const @This(), index: u32, out: *i32) com.ComError!com.HRESULT {
            if (index >= self.samples.len) return error.InvalidArg;
            out.* = self.samples[index] orelse return com.S_FALSE;
            return com.S_OK;
        }
    };

    try std.testing.expect(com.implements(Device, IDevice));
    const DeviceObject = com.Implement(Device, IDevice);
    var obj = DeviceObject.init(.{ .samples = .{ -42, null } });
    const device = obj.asInterface(IDevice);
    defer device.release();

    var width: u32 = 0;
    try std.testing.expectEqual(com.S_OK, device.vtable().GetWidth(device.asRaw(), &width));
    try std.testing.expectEqual(@as(u32, 2), width);

    // HRESULT aliases i32. ReadSample returns data while TryReadSample returns a status code.
    var sample: i32 = 0;
    try std.testing.expectEqual(com.S_OK, device.call(.ReadSample, .{ 0, &sample }));
    try std.testing.expectEqual(@as(i32, -42), sample);
    try std.testing.expectEqual(com.E_INVALIDARG, device.call(.ReadSample, .{ width, &sample }));
    try std.testing.expectEqual(@as(i32, -42), sample);
    try std.testing.expectEqual(com.E_FAIL, device.call(.ReadSample, .{ 1, &sample }));
    try std.testing.expectEqual(@as(i32, -42), sample);
    try std.testing.expectEqual(com.S_FALSE, device.call(.TryReadSample, .{ 1, &sample }));
}

//----------------------------------------------------------------------------------------------------------------------
test "7c. implicit output requires matching inputs, a final *T, and HRESULT" {
    const Reader = struct {
        pub fn Read(_: *@This(), _: u32) com.ComError!i32 {
            return 42;
        }
    };

    inline for (.{
        fn (i32, *i32) com.HRESULT,
        fn (u32, *u32) com.HRESULT,
        fn (u32, *const i32) com.HRESULT,
        fn (u32, ?*i32) com.HRESULT,
        fn (u32, [*]i32) com.HRESULT,
        fn (u32, i32) com.HRESULT,
        fn (u32, *i32, *i32) com.HRESULT,
        fn (u32, *i32) u32,
    }) |Signature| {
        const IReader = com.Interface(
            "30000000-0000-0000-c000-000000000003",
            com.IUnknown,
            .{ .Read = Signature },
        );
        try std.testing.expect(!com.implements(Reader, IReader));
    }
}

//======================================================================================================================
// 8. Arity Coverage (0, 1, 8, 16, and 32 Parameters on Secondary Slot)
//======================================================================================================================
const IArityStress = com.Interface(
    "40000000-0000-0000-c000-000000000001",
    com.IUnknown,
    .{
        .Arity0 = fn () i32,
        .Arity1 = fn (i32) i32,
        .Arity8 = fn (i32, i32, i32, i32, i32, i32, i32, i32) i32,
        .Arity16 = fn (
            i32,
            i32,
            i32,
            i32,
            i32,
            i32,
            i32,
            i32,
            i32,
            i32,
            i32,
            i32,
            i32,
            i32,
            i32,
            i32,
        ) i32,
        .Arity32 = fn (
            i32,
            i32,
            i32,
            i32,
            i32,
            i32,
            i32,
            i32,
            i32,
            i32,
            i32,
            i32,
            i32,
            i32,
            i32,
            i32,
            i32,
            i32,
            i32,
            i32,
            i32,
            i32,
            i32,
            i32,
            i32,
            i32,
            i32,
            i32,
            i32,
            i32,
            i32,
            i32,
        ) i32,
    },
);

//----------------------------------------------------------------------------------------------------------------------
const ArityStressImpl = struct {
    value: i32 = 1000,

    pub fn GetValue(self: *const @This(), out: *i32) com.HRESULT {
        out.* = self.value;
        return com.S_OK;
    }

    pub fn SetValue(self: *@This(), v: i32) com.HRESULT {
        self.value = v;
        return com.S_OK;
    }

    pub fn Arity0(self: *const @This()) i32 {
        return self.value;
    }

    pub fn Arity1(self: *const @This(), a0: i32) i32 {
        return self.value + a0;
    }

    pub fn Arity8(
        self: *const @This(),
        a0: i32,
        a1: i32,
        a2: i32,
        a3: i32,
        a4: i32,
        a5: i32,
        a6: i32,
        a7: i32,
    ) i32 {
        return self.value + a0 + 2 * a1 + 3 * a2 + 4 * a3 + 5 * a4 + 6 * a5 + 7 * a6 + 8 * a7;
    }

    pub fn Arity16(
        self: *const @This(),
        a0: i32,
        a1: i32,
        a2: i32,
        a3: i32,
        a4: i32,
        a5: i32,
        a6: i32,
        a7: i32,
        a8: i32,
        a9: i32,
        a10: i32,
        a11: i32,
        a12: i32,
        a13: i32,
        a14: i32,
        a15: i32,
    ) i32 {
        return self.value +
            (a0 + a1 + a2 + a3 + a4 + a5 + a6 + a7) +
            10 * (a8 + a9 + a10 + a11 + a12 + a13 + a14 + a15);
    }

    pub fn Arity32(
        self: *const @This(),
        a0: i32,
        a1: i32,
        a2: i32,
        a3: i32,
        a4: i32,
        a5: i32,
        a6: i32,
        a7: i32,
        a8: i32,
        a9: i32,
        a10: i32,
        a11: i32,
        a12: i32,
        a13: i32,
        a14: i32,
        a15: i32,
        a16: i32,
        a17: i32,
        a18: i32,
        a19: i32,
        a20: i32,
        a21: i32,
        a22: i32,
        a23: i32,
        a24: i32,
        a25: i32,
        a26: i32,
        a27: i32,
        a28: i32,
        a29: i32,
        a30: i32,
        a31: i32,
    ) i32 {
        // Weighted sum sensitive to positional parameter corruption across registers and stack!
        return self.value +
            1 * a0 + 2 * a1 + 3 * a2 + 4 * a3 + 5 * a4 + 6 * a5 + 7 * a6 + 8 * a7 +
            9 * a8 + 10 * a9 + 11 * a10 + 12 * a11 + 13 * a12 + 14 * a13 + 15 * a14 + 16 * a15 +
            17 * a16 + 18 * a17 + 19 * a18 + 20 * a19 + 21 * a20 + 22 * a21 + 23 * a22 + 24 * a23 +
            25 * a24 + 26 * a25 + 27 * a26 + 28 * a27 + 29 * a28 + 30 * a29 + 31 * a30 + 32 * a31;
    }
};

//----------------------------------------------------------------------------------------------------------------------
test "8. arity 0, 1, 8, 16, and 32 thunks on secondary COM slot" {
    const ArityObj = com.Implement(ArityStressImpl, .{ IValue, IArityStress });
    const arity_iface = try ArityObj.createInterface(
        std.testing.allocator,
        IArityStress,
        .{ .value = 1000 },
    );
    defer arity_iface.release();

    try std.testing.expectEqual(@as(i32, 1000), arity_iface.call(.Arity0, .{}));
    try std.testing.expectEqual(@as(i32, 1042), arity_iface.call(.Arity1, .{42}));

    // 1*1 + 2*1 + ... + 8*1 = 36 -> 1036
    try std.testing.expectEqual(
        @as(i32, 1036),
        arity_iface.call(.Arity8, .{ 1, 1, 1, 1, 1, 1, 1, 1 }),
    );

    // 8*1 + 10*(8*2) = 8 + 160 = 168 -> 1168
    try std.testing.expectEqual(
        @as(i32, 1168),
        arity_iface.call(.Arity16, .{
            1, 1, 1, 1, 1, 1, 1, 1,
            2, 2, 2, 2, 2, 2, 2, 2,
        }),
    );

    // Sum of i^2 for i = 1..32 is 32 * 33 * 65 / 6 = 11440 -> 1000 + 11440 = 12440
    try std.testing.expectEqual(
        @as(i32, 12440),
        arity_iface.call(.Arity32, .{
            1,  2,  3,  4,  5,  6,  7,  8,
            9,  10, 11, 12, 13, 14, 15, 16,
            17, 18, 19, 20, 21, 22, 23, 24,
            25, 26, 27, 28, 29, 30, 31, 32,
        }),
    );
}

//======================================================================================================================
// 9. Compile-Time Interface Conformance Predicates
//======================================================================================================================
test "9. compile-time implements, assertImplements, isInterface, and inheritsFrom" {
    const MissingMethodImpl = struct {
        pub fn GetValue(_: *@This(), out: *i32) com.HRESULT {
            out.* = 0;
            return com.S_OK;
        }
    };

    const WrongParamTypeImpl = struct {
        pub fn GetValue(_: *@This(), out: *u32) com.HRESULT {
            out.* = 0;
            return com.S_OK;
        }

        pub fn SetValue(_: *@This(), _: i32) com.HRESULT {
            return com.S_OK;
        }
    };

    const WrongArityImpl = struct {
        pub fn GetValue(_: *@This(), out: *i32, _: i32) com.HRESULT {
            out.* = 0;
            return com.S_OK;
        }

        pub fn SetValue(_: *@This(), _: i32) com.HRESULT {
            return com.S_OK;
        }
    };

    const WrongReturnTypeImpl = struct {
        pub fn GetValue(_: *@This(), out: *i32) bool {
            out.* = 0;
            return true;
        }

        pub fn SetValue(_: *@This(), _: i32) com.HRESULT {
            return com.S_OK;
        }
    };

    const ValueByCopyReceiverImpl = struct {
        pub fn GetValue(_: @This(), out: *i32) com.HRESULT {
            out.* = 0;
            return com.S_OK;
        }

        pub fn SetValue(_: *@This(), _: i32) com.HRESULT {
            return com.S_OK;
        }
    };

    comptime {
        com.assertImplements(Value, IValue);
        com.assertImplements(MultiComponent, IValue);
        com.assertImplements(MultiComponent, IPersist);
        com.assertImplements(MultiComponent, IMetrics);
        com.assertImplements(ValidatedStoreImpl, IValidatedStore);
        com.assertImplements(struct {}, com.IUnknown);
    }

    try std.testing.expect(comptime com.isInterface(com.IUnknown));
    try std.testing.expect(comptime com.isInterface(IValue));
    try std.testing.expect(comptime !com.isInterface(Value));
    try std.testing.expect(comptime com.inheritsFrom(ILeaf, com.IUnknown));
    try std.testing.expect(comptime com.inheritsFrom(ILeaf, IBase));
    try std.testing.expect(comptime !com.inheritsFrom(IBase, ILeaf));

    try std.testing.expect(comptime com.implements(Value, IValue));
    try std.testing.expect(comptime !com.implements(MissingMethodImpl, IValue));
    try std.testing.expect(comptime !com.implements(WrongParamTypeImpl, IValue));
    try std.testing.expect(comptime !com.implements(WrongArityImpl, IValue));
    try std.testing.expect(comptime !com.implements(WrongReturnTypeImpl, IValue));
    try std.testing.expect(comptime !com.implements(ValueByCopyReceiverImpl, IValue));
    try std.testing.expect(comptime !com.implements(u32, IValue));
}

//======================================================================================================================
// 10. Raw C/C++ ABI Caller Simulation & Batch Symbol Export (`com.exportMethods`)
//======================================================================================================================
const ExportedAccumulator = struct {
    total: i32 = 0,

    pub fn get(self: *const @This()) i32 {
        return self.total;
    }

    pub fn add(self: *@This(), delta: i32) i32 {
        self.total += delta;
        return self.total;
    }

    pub fn reset(self: *@This()) void {
        self.total = 0;
    }

    pub fn trySetPositive(self: *@This(), v: i32) com.ComError!void {
        if (v <= 0) return error.InvalidArg;
        self.total = v;
    }

    pub fn magicVersion() u32 {
        return 0x2026_0017;
    }
};

//----------------------------------------------------------------------------------------------------------------------
comptime {
    com.exportMethods(ExportedAccumulator, .{
        .prefix = "zig_com_sdk_acc_",
        .methods = .{ "get", "add", "reset", "trySetPositive", "magicVersion" },
    });
}

//----------------------------------------------------------------------------------------------------------------------
extern fn zig_com_sdk_acc_get(self: *anyopaque) callconv(.c) i32;

//----------------------------------------------------------------------------------------------------------------------
extern fn zig_com_sdk_acc_add(self: *anyopaque, delta: i32) callconv(.c) i32;

//----------------------------------------------------------------------------------------------------------------------
extern fn zig_com_sdk_acc_reset(self: *anyopaque) callconv(.c) void;

//----------------------------------------------------------------------------------------------------------------------
extern fn zig_com_sdk_acc_trySetPositive(self: *anyopaque, v: i32) callconv(.c) com.HRESULT;

//----------------------------------------------------------------------------------------------------------------------
extern fn zig_com_sdk_acc_magicVersion() callconv(.c) u32;

//----------------------------------------------------------------------------------------------------------------------
test "10a. raw C ABI COM caller simulation via hand-written extern struct VTable" {
    const cc = com.abi.calling_convention;

    // Independent C-style COM header layout (`struct IValueVtbl` + `struct IValue`)
    const C_IValueVtbl = extern struct {
        QueryInterface: *const fn (*anyopaque, ?*const com.GUID, ?*?*anyopaque) callconv(cc) i32,

        AddRef: *const fn (*anyopaque) callconv(cc) u32,

        Release: *const fn (*anyopaque) callconv(cc) u32,

        GetValue: *const fn (*anyopaque, *i32) callconv(cc) i32,

        SetValue: *const fn (*anyopaque, i32) callconv(cc) i32,
    };
    const C_IValue = extern struct {
        lpVtbl: *const C_IValueVtbl,
    };

    const obj = try ValueObject.create(std.testing.allocator, .{ .value = 777 });
    const zig_iface = obj.asInterface(IValue);

    // Hand the raw pointer across the "C/C++ FFI boundary"
    const c_ptr: *C_IValue = @ptrCast(@alignCast(zig_iface.asRaw()));

    try std.testing.expectEqual(@as(u32, 2), c_ptr.lpVtbl.AddRef(c_ptr));

    var c_val: i32 = 0;
    try std.testing.expectEqual(com.S_OK, c_ptr.lpVtbl.GetValue(c_ptr, &c_val));
    try std.testing.expectEqual(@as(i32, 777), c_val);

    try std.testing.expectEqual(com.S_OK, c_ptr.lpVtbl.SetValue(c_ptr, 888));
    try std.testing.expectEqual(com.S_OK, c_ptr.lpVtbl.GetValue(c_ptr, &c_val));
    try std.testing.expectEqual(@as(i32, 888), c_val);

    var queried_unk: ?*anyopaque = null;
    try std.testing.expectEqual(
        com.S_OK,
        c_ptr.lpVtbl.QueryInterface(c_ptr, &com.IUnknown.IID, &queried_unk),
    );
    try std.testing.expect(queried_unk != null);
    const c_unk: *C_IValue = @ptrCast(@alignCast(queried_unk.?));

    try std.testing.expectEqual(@as(u32, 2), c_unk.lpVtbl.Release(c_unk));
    try std.testing.expectEqual(@as(u32, 1), c_ptr.lpVtbl.Release(c_ptr));
    try std.testing.expectEqual(@as(u32, 0), c_ptr.lpVtbl.Release(c_ptr));
}

//----------------------------------------------------------------------------------------------------------------------
test "10b. com.exportMethods batch C-ABI linker symbols work end-to-end" {
    var acc = ExportedAccumulator{ .total = 5 };
    const raw: *anyopaque = @ptrCast(&acc);

    try std.testing.expectEqual(@as(u32, 0x2026_0017), zig_com_sdk_acc_magicVersion());
    try std.testing.expectEqual(@as(i32, 5), zig_com_sdk_acc_get(raw));
    try std.testing.expectEqual(@as(i32, 20), zig_com_sdk_acc_add(raw, 15));
    try std.testing.expectEqual(com.E_INVALIDARG, zig_com_sdk_acc_trySetPositive(raw, -3));
    try std.testing.expectEqual(@as(i32, 20), zig_com_sdk_acc_get(raw));
    try std.testing.expectEqual(com.S_OK, zig_com_sdk_acc_trySetPositive(raw, 99));
    try std.testing.expectEqual(@as(i32, 99), zig_com_sdk_acc_get(raw));

    zig_com_sdk_acc_reset(raw);
    try std.testing.expectEqual(@as(i32, 0), zig_com_sdk_acc_get(raw));
}
