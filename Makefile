PROJECT := netnsctl
PROJECT_URL := netnsctl

PREFIX ?= /usr/local
DESTDIR ?=
MANIFEST := /var/lib/$(PROJECT)/manifest

BIN_DIR = $(DESTDIR)$(PREFIX)/bin
LIB_DIR = $(DESTDIR)$(PREFIX)/lib/$(PROJECT)
SYSTEMD_DIR ?= $(DESTDIR)/lib/systemd/system

LIBS := "common.sh"
BINS := "netnsctl.sh" "netns-autoctl.sh"
SYSTEMD := "netns@.service" "netns-auto@.service" "netns-auto-watch.service"
DIRS := "$(DESTDIR)/etc/netns" "$(DESTDIR)/etc/netns-auto"

.PHONY: all install uninstall list

all:
	@echo "Usage: make install [PREFIX=/usr/local]"
	@echo "       make uninstall"
	@echo "       make list"

_dirs:
	@install -d /var/lib/$(PROJECT) $(BIN_DIR) $(LIB_DIR) $(SYSTEMD_DIR) $(DIRS)
	@: > $(MANIFEST)

_libs: _dirs
	@for lib in $(LIBS); do \
		install -m 644 $$lib $(LIB_DIR)/; \
		echo $(LIB_DIR)/$$(basename $$lib) >> $(MANIFEST); \
		echo "[lib] $$lib"; \
	done

_bins: _dirs
	@for script in $(BINS); do \
		name=$$(basename $$script .sh); \
		dest=$(BIN_DIR)/$$name; \
		head -1 $$script > $$dest; \
		echo "# Source: $(PROJECT_URL)" >> $$dest; \
		tail -n +2 $$script | sed 's|^#$$LIB_DIR$$|LIB_DIR="$(LIB_DIR)"|' >> $$dest; \
		chmod 755 $$dest; \
		echo $$dest >> $(MANIFEST); \
		echo "[bin] $$name"; \
	done

_systemd: _dirs
	@for unit in $(SYSTEMD); do \
		name=$$(basename $$unit); \
		install -m 644 $$unit $(SYSTEMD_DIR)/$$name; \
		echo $(SYSTEMD_DIR)/$$name >> $(MANIFEST); \
		echo "[systemd] $$name"; \
	done

	@for unit_generator in $(SYSTEMD_GENERATORS); do \
		name=$$(basename $$unit_generator .sh); \
		dest=$(SYSTEMD_GENERATORS_DIR)/$$name; \
		head -1 $$unit_generator > $$dest; \
		echo "# Source: $(PROJECT_URL)" >> $$dest; \
		tail -n +2 $$unit_generator | sed 's|^#$$LIB_DIR$$|LIB_DIR="$(LIB_DIR)"|' >> $$dest; \
		chmod 755 $$dest; \
		echo $$dest >> $(MANIFEST); \
		echo "[systemd-generator] $$name"; \
	done

	@if [ -n "$(SYSTEMD)" ] || [ -n "$(SYSTEMD_GENERATORS)" ]; then \
		systemctl daemon-reload 2>/dev/null || true; \
	fi

install: uninstall _dirs _libs _bins _systemd
	@echo ""
	@echo "Installed $(words $(LIBS)) libraries, $(words $(BINS)) binaries, $(words $(SYSTEMD)) units"

uninstall:
	@if [ -f $(MANIFEST) ]; then \
		while read -r f; do \
			rm -f "$$f" && echo "Removed: $$f"; \
		done < $(MANIFEST); \
		rm -f $(MANIFEST); \
		systemctl daemon-reload 2>/dev/null || true; \
	fi