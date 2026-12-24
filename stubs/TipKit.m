// Tips.configure options newer than Darling's TipKit. The tips group container becomes the app's default store, and
// the analytics engine option becomes that same option again.
IMPORT(void, defaultStore, "$s6TipKit4TipsO19ConfigurationOptionV17DatastoreLocationV18applicationDefaultAGvgZ",
       (INDIRECT void *out))
IMPORT(void, storeOption, "$s6TipKit4TipsO19ConfigurationOptionV17datastoreLocationyA2E09DatastoreG0VFZ",
       (INDIRECT void *out, void *location))
IMPORT(struct r2, storeType, "$s6TipKit4TipsO19ConfigurationOptionV17DatastoreLocationVMa", (long request))

PROVIDE(void, groupContainer, "_$s6TipKit4TipsO19ConfigurationOptionV17DatastoreLocationV18tipsGroupContainerAGvgZ",
        (INDIRECT void *out)) {
    defaultStore(out);
}

PROVIDE(void, analyticsOption, "_$s6TipKit4TipsO19ConfigurationOptionV15analyticsEngineyA2E09AnalyticsG0VFZ",
        (INDIRECT void *out, void *engine)) {
    void *location = __builtin_alloca(swiftSize(storeType(0).a));
    defaultStore(location);
    storeOption(out, location);
}

// Safari's tips use rules that Darling's TipKit cannot evaluate, so no tip is ever ready to show.
IMPORT(struct r2, statusType, "$s6TipKit4TipsO6StatusOMa", (long request))

PROVIDE(void, status, "_$s6TipKit0A0PAAE6statusAA4TipsO6StatusOvg", (INDIRECT void *out)) {
    // The case with a payload comes first
    long type = statusType(0).a;

    enum { invalidated, pending, available };

    ((void (*)(void *, unsigned, long))((void ***)type)[-1][13])(out, pending, type);
}

PROVIDE(BOOL, shouldDisplay, "_$s6TipKit0A0PAAE13shouldDisplaySbvg", (void)) { return 0; }

extern char emptyArray[] __asm__("__swiftEmptyArrayStorage");

PROVIDE(void *, ruleArray, "_$s6TipKit4TipsO11RuleBuilderV15buildExpressionySayAC0D0VGAHFZ", (void)) {
    return emptyArray;
}

PROVIDE(void *, ruleBlock, "_$s6TipKit4TipsO11RuleBuilderV17buildPartialBlock5firstSayAC0D0VGAJ_tFZ", (void)) {
    return emptyArray;
}

PROVIDE(void *, optionArray, "_$s6TipKit4TipsO14OptionsBuilderV16buildFinalResultySayAA0A6Option_pGxAaGRzlFZ", (void)) {
    return emptyArray;
}
IMPORT(struct r2, ruleType, "$s6TipKit4TipsO4RuleVMa", (long request))

PROVIDE(
    void, ruleInit,
    "_$s6TipKit4TipsO4RuleVyAeC5EventVy_xG_AA0E19PredicateExpression_pSb6Output10Foundation0fG0PRts_XPAK0F11ExpressionsO8VariableVy_AHGXEtcSeRzSERzs8SendableRzlufC",
    (INDIRECT char *out)) {
    for (long i = 0, n = swiftSize(ruleType(0).a); i < n; i++)
        out[i] = 0;
}
