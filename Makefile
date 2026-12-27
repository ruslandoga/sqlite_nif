ifeq ($(strip $(MIX_APP_PATH)),)
$(error MIX_APP_PATH is required. Run mix compile to build XQLite)
endif

KERNEL_NAME := $(shell uname -s)
PRIV := $(MIX_APP_PATH)/priv
BUILD := $(MIX_APP_PATH)/obj
LIB := $(PRIV)/xqlite.so

# Run mix clean after changing XQLITE_CFLAGS or XQLITE_LDFLAGS.
CFLAGS = -Ic_src -I"$(ERTS_INCLUDE_DIR)" -fPIC -pedantic -Wall -Wextra -Werror \
	-Wno-unused-parameter -Wno-unused-variable -Wno-unused-function -Wno-unused-but-set-variable \
	-Wno-unused-value -Wno-unused-label -Wno-unused-result -Wno-unused-local-typedefs

ifneq ($(filter dev test,$(MIX_ENV)),)
	CFLAGS += -g
else
	CFLAGS += -O3 -DNDEBUG
endif

ifeq ($(KERNEL_NAME), Darwin)
	LDFLAGS += -dynamiclib -undefined dynamic_lookup
else ifeq ($(KERNEL_NAME), Linux)
	LDFLAGS += -shared
else
$(error Unsupported operating system $(KERNEL_NAME))
endif

.PHONY: all
all: $(LIB)

$(LIB): $(BUILD)/sqlite3.o $(BUILD)/xqlite.o | $(PRIV)
	@echo " LD $(notdir $@)"
	$(CC) $^ $(LDFLAGS) $(XQLITE_LDFLAGS) -o $@

$(BUILD)/xqlite.o: c_src/sqlite3.h

$(BUILD)/%.o: c_src/%.c Makefile | $(BUILD)
	@echo " CC $(notdir $@)"
	$(CC) $(CFLAGS) $(XQLITE_CFLAGS) -c $< -o $@

$(PRIV) $(BUILD):
	mkdir -p $@

ifndef V
.SILENT:
endif
