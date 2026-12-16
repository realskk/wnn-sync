# SPDX-License-Identifier: GPL-2.0-or-later
CC = cc
CFLAGS = -O2 -std=c11 -Wall -Wextra
CPPFLAGS =
LDFLAGS =
LDLIBS = -lwnn
COMMANDS = wnn-dic-search wnn-dic-add wnn-dic-delete wnn-dic-save
all: $(COMMANDS) wnn-dic-lock
$(COMMANDS): wnn-client.c wnn-client.h
	$(CC) $(CPPFLAGS) $(CFLAGS) $@.c wnn-client.c $(LDFLAGS) $(LDLIBS) -o $@
wnn-dic-lock: wnn-dic-lock.c
	$(CC) $(CFLAGS) wnn-dic-lock.c -o $@
clean:
	rm -f $(COMMANDS) wnn-dic-lock
.PHONY: all clean $(COMMANDS)
