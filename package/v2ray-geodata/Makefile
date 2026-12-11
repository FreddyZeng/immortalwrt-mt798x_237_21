#
# Copyright (C) 2015-2016 OpenWrt.org
#
# This is free software, licensed under the GNU General Public License v3.
#

include $(TOPDIR)/rules.mk

PKG_NAME:=v2ray-geodata
GEOIP_VERSION:=202612111518
GEOSITE_VERSION:=202612112204
PKG_VERSION:=$(GEOSITE_VERSION)
PKG_RELEASE:=1

PKG_BUILD_DIR:=$(BUILD_DIR)/$(PKG_NAME)-$(GEOIP_VERSION)-$(GEOSITE_VERSION)

PKG_MAINTAINER:=sbwml <admin@cooluc.com>

include $(INCLUDE_DIR)/package.mk

define Package/v2ray-geodata/default
  SECTION:=net
  CATEGORY:=Network
  SUBMENU:=IP Addresses and Names
  URL:=https://www.v2fly.org
  PKGARCH:=all
endef

define Package/v2ray-geoip
  $(call Package/v2ray-geodata/default)
  TITLE:=GeoIP List for V2Ray
  LICENSE:=CC-BY-SA-4.0
endef

define Package/v2ray-geosite
  $(call Package/v2ray-geodata/default)
  TITLE:=Geosite List for V2Ray
  LICENSE:=GPL-3.0
endef

# Keep both assets in the OpenWrt download cache. Updating a tag also
# requires updating the corresponding independently verified SHA-256.
GEOIP_FILE:=geoip-only-cn-private-$(GEOIP_VERSION).dat
GEOSITE_FILE:=geosite-$(GEOSITE_VERSION).dat
GEOIP_HASH:=e0c0f181e5ecea6e9d8cdf35ed555d30ee0da1d80502e5ee69c89c814d5b9da5
GEOSITE_HASH:=593c8b7bc379ca8eebf068fb5b2abebe18a5e5e5283ab118e1a077e77d05f6b0

define Download/geoip
  FILE:=$(GEOIP_FILE)
  URL:=https://github.com/Loyalsoldier/geoip/releases/download/$(GEOIP_VERSION)
  URL_FILE:=geoip-only-cn-private.dat
  HASH:=$(GEOIP_HASH)
endef
$(eval $(call Download,geoip))

define Download/geosite
  FILE:=$(GEOSITE_FILE)
  URL:=https://github.com/Loyalsoldier/v2ray-rules-dat/releases/download/$(GEOSITE_VERSION)
  URL_FILE:=geosite.dat
  HASH:=$(GEOSITE_HASH)
endef
$(eval $(call Download,geosite))

define Build/Prepare
	$(CP) $(DL_DIR)/$(GEOIP_FILE) $(PKG_BUILD_DIR)/geoip.dat
	$(CP) $(DL_DIR)/$(GEOSITE_FILE) $(PKG_BUILD_DIR)/geosite.dat
	cd $(PKG_BUILD_DIR) && printf '%s  %s\n' $(GEOIP_HASH) geoip.dat $(GEOSITE_HASH) geosite.dat | sha256sum -c -
endef

define Build/Compile
endef

define Package/v2ray-geoip/install
	$(INSTALL_DIR) $(1)/usr/share/v2ray
	$(INSTALL_DATA) $(PKG_BUILD_DIR)/geoip.dat $(1)/usr/share/v2ray/geoip.dat
endef

define Package/v2ray-geosite/install
	$(INSTALL_DIR) $(1)/usr/share/v2ray
	$(INSTALL_DATA) $(PKG_BUILD_DIR)/geosite.dat $(1)/usr/share/v2ray/geosite.dat
endef

$(eval $(call BuildPackage,v2ray-geoip))
$(eval $(call BuildPackage,v2ray-geosite))
