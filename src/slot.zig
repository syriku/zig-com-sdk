//======================================================================================================================
// COM object recovery from a VTable slot
//======================================================================================================================
pub inline fn parentFromSlot(
    comptime ComObject: type,
    comptime Slots: type,
    comptime slot_field_name: []const u8,
    comptime SlotRaw: type,
    this: *anyopaque,
) *ComObject {
    const slot_ptr: *SlotRaw = @ptrCast(@alignCast(this));
    const slots_ptr: *Slots = @fieldParentPtr(slot_field_name, slot_ptr);
    return @alignCast(@fieldParentPtr("slots", slots_ptr));
}
