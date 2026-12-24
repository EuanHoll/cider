// The first Mac program to try: memory, files and floating point numbers in printf(). It ends with 7.
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

int main(int argc, char **argv) {
    char *p = malloc(100000);
    strcpy(p, "malloc works");
    printf("hello, %s; %d arguments, pi = %.5f, HOME=%s\n", p, argc - 1, 3.14159265, getenv("HOME"));
    free(p);
    return 7;
}
