#!/bin/bash
# lib/tools/gcp.sh -- the optional GCP tunnel for n8n.
#
# Split out of install.sh; sourced by both the TUI and --api so there is one
# implementation of every tool.

setup_n8n_gcp() {
    confirm_action "Configure GCP Bridge" || return 0
    echo -e "\n${BLUE}[GCP] GCP BRIDGE (SSH TUNNEL) CONFIGURATION${NC}"

    local valid_ip=0
    while [ $valid_ip -eq 0 ]; do
        read -p "Enter your GCP VM IP (e.g., 35.192.123.45): " GCP_IP
        if [[ "$GCP_IP" =~ ^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$ ]]; then
            local oct1 oct2 oct3 oct4
            IFS='.' read -r oct1 oct2 oct3 oct4 <<< "$GCP_IP"
            # Strip leading zeros to prevent octal interpretation in bash
            oct1=${oct1#0}; oct2=${oct2#0}; oct3=${oct3#0}; oct4=${oct4#0}
            # Use pattern matching to avoid octal issues
            if [[ "$oct1" =~ ^[0-9]+$ ]] && [[ "$oct2" =~ ^[0-9]+$ ]] && [[ "$oct3" =~ ^[0-9]+$ ]] && [[ "$oct4" =~ ^[0-9]+$ ]]; then
                if [ "$oct1" -le 255 ] && [ "$oct2" -le 255 ] && [ "$oct3" -le 255 ] && [ "$oct4" -le 255 ]; then
                    valid_ip=1
                else
                    error_msg "Invalid IP address octets"
                fi
            else
                error_msg "Invalid IP address octets"
            fi
        else
            error_msg "Invalid IP format (use x.x.x.x)"
        fi
    done

    local valid_user=0
    while [ $valid_user -eq 0 ]; do
        read -p "Enter your GCP VM Username (e.g., n8n_admin): " GCP_USER
        if [[ "$GCP_USER" =~ ^[a-zA-Z][a-zA-Z0-9_-]*$ ]]; then
            valid_user=1
        else
            error_msg "Invalid username (alphanumeric, dash, underscore only)"
        fi
    done

    status_msg "Creating tunnel configuration"
    cat <<EOF > "$HOME/n8n_server/config/tunnel.conf"
TUNNEL_CMD="autossh -M 0 -o 'ServerAliveInterval 30' -o 'ServerAliveCountMax 3' -o 'StrictHostKeyChecking=no' -i ~/.ssh/gcp_vm -N -R 5678:localhost:5678 ${GCP_USER}@${GCP_IP}"
EOF
    success_msg
    
    echo -e "\n${GREEN}GCP Bridge configured!${NC}"
    echo -e "Ensure your GCP VM firewall allows port 5678 and that you have SSH keys set up."
    echo -e "Test: ${YELLOW}~/n8n_server/scripts/n8n-monitor.sh${NC}"
    wait_to_continue
}

# --- 8. OLLAMA INSTALLATION ---
