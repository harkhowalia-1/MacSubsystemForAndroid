#!/vendor/bin/sh
# Mac Android Subsystem - populate /dev/virtio-ports/<port-name> symlinks from
# /sys/class/virtio-ports/vport*p*/name and ensure mediacodec access permissions.

if [ ! -d /dev/virtio-ports ]; then
    mkdir -p /dev/virtio-ports
    chmod 0755 /dev/virtio-ports
fi

for sys_port in /sys/class/virtio-ports/vport*p*; do
    [ -e "${sys_port}/name" ] || continue
    port_name="$(cat "${sys_port}/name" 2>/dev/null)"
    [ -n "${port_name}" ] || continue
    dev_name="$(basename "${sys_port}")"
    dev_node="/dev/${dev_name}"
    if [ -c "${dev_node}" ]; then
        if [ "${port_name}" = "com.mas.videotoolbox" ]; then
            chown mediacodec:system "${dev_node}"
            chmod 0660 "${dev_node}"
        elif [ "${port_name}" = "com.mas.display" ]; then
            chown system:system "${dev_node}"
            chmod 0660 "${dev_node}"
        fi
        rm -f "/dev/virtio-ports/${port_name}"
        ln -s "${dev_node}" "/dev/virtio-ports/${port_name}"
    fi
done

for pmem_dev in /dev/block/pmem0 /dev/block/pmem1 /dev/block/pmem2 /dev/block/pmem3; do
    if [ -b "${pmem_dev}" ]; then
        chown mediacodec:system "${pmem_dev}"
        chmod 0660 "${pmem_dev}"
    fi
done
