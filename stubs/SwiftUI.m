// SwiftUI functions that Safari's settings and sheets use and Darling's SwiftUI has under another name or not yet.
extern void *swift_retain(void *);

static void *copyOf(void *value, long type, void *room) {
    return ((void *(*)(void *, void *, long))((void ***)type)[-1][2])(room, value, type);
}

// ForEach.create(_:id:content:) is ForEach.init(_:id:content:) for contents of any kind, and the initializer does not
// use that they are views. An initializer takes over its arguments; a static function only borrows them.
IMPORT(void, forEachInit, "$s7SwiftUI7ForEachVA2A4ViewR0_rlE_2id7contentACyxq_q0_Gx_s7KeyPathCy7ElementQzq_Gq0_AKctcfC",
       (INDIRECT void *out, void *data, void *id, void *content, void *context, long Data, long ID, long Content,
        void *collection, void *hashable, void *view))

PROVIDE(void, forEachCreate, "_$s7SwiftUI7ForEachVAAE6create_2id7contentACyxq_q0_Gx_s7KeyPathCy7ElementQzq_Gq0_AKctFZ",
        (INDIRECT void *out, void *data, void *id, void *content, void *context, long Data, long ID, long Content,
         void *collection, void *hashable)) {
    void *copy = copyOf(data, Data, __builtin_alloca(swiftSize(Data) + 16));
    forEachInit(out, copy, swift_retain(id), content, swift_retain(context), Data, ID, Content, collection, hashable,
                0);
}
