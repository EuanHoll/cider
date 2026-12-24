// Where a shader finds its uniform blocks. ANGLE uses the places 0-15 for vertices, 16-19 for its own numbers, 20-23
// for results, 24 for the buffer of pointers.
#define CIDER_BLOCKS_AT 24
#define CIDER_BLOCK_AT(i) ((i) < 7 ? 24 + (i) : 22 - (i)) // 24 to 30, then 15 downwards
