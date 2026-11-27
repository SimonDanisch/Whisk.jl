// <termios.h> for wasm: there are no terminals; sys.c only reports the struct's size.
#ifndef WHISK_TERMIOS_H
#define WHISK_TERMIOS_H
struct termios { int unused; };
#endif
