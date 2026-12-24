// webglstore.m: translated shaders kept on disk.
void SOWShaderFolder(NSString *path);           // where; without it nothing is kept
void SOWShaderWords(const char *words);         // on this thread: the words given with the next shader; NULL: do not keep it
void *SOWShaderStore(void *handle, const char *name);
