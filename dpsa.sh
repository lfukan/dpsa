#!/bin/bash

_check_deps() {
  local missing=0
  for cmd in docker awk; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
      echo -e "\033[31mError:\033[0m Required command '$cmd' is not installed or not in PATH." >&2
      missing=1
    fi
  done
  if [[ -n "$1" && "$1" =~ ^[0-9]+$ ]]; then
    if ! command -v watch >/dev/null 2>&1; then
      echo -e "\033[31mError:\033[0m 'watch' is required for interval mode (dpsa N)." >&2
      missing=1
    fi
  fi
  return $missing
}

_dpsa_table() {
  if [[ -n "$INTERVAL" ]]; then
    local left="Every ${INTERVAL}s: dpsa${DPSA_COMPACT:+ c}"
    local right="$(hostname): $(date)"
    local term_width=$(tput cols 2>/dev/null || echo 80)
    local spaces=$(( term_width - ${#left} - ${#right} ))
    (( spaces < 1 )) && spaces=1
    printf "%s%*s%s\n\n" "$left" $spaces "" "$right"
  fi

  # Colour only on a terminal (or under watch -c), and never when NO_COLOR is set
  local color=0
  if [[ -z "$NO_COLOR" && ( -t 1 || -n "$DPSA_COLOR" ) ]]; then color=1; fi

  docker ps -a --format '{{.ID}}|{{.Names}}|{{.Image}}|{{.Status}}|{{.Ports}}|{{.Label "com.docker.compose.project"}}|{{.Label "com.docker.compose.project.config_files"}}|{{.Label "com.docker.compose.project.working_dir"}}' |
  awk -F"|" -v color="$color" -v compact="${DPSA_COMPACT:-0}" '
function rep(n,ch,    i,s){s="";for(i=0;i<n;i++)s=s ch;return s}
# Group order: empty (standalone) sorts last, others alphabetically
function _gt(a,b){ if(a=="") return b!=""; if(b=="") return 0; return a>b }
# Wrap text in an ANSI colour code (no-op when colour is off)
function c(code,s){ return (color && code != "") ? "\033[" code "m" s "\033[0m" : s }
# Pad to width first, then colour, so escape codes do not break alignment
function cell(code,w,s){ return c(code, sprintf("%-*s", w, s)) }
function max(a,b){ return a>b?a:b }
BEGIN{
  th_id="CONTAINER ID"; th_name="CONTAINER NAME"; th_img="IMAGE:TAG";
  th_stat="STATUS"; th_health="HEALTH"; th_ports="PORTS";
  w_id=length(th_id); w_name=length(th_name); w_img=length(th_img);
  w_stat=length(th_stat); w_health=length(th_health); w_ports=length(th_ports);
}
{
  row++;
  id[row]=$1; name[row]=$2;

  # Compose project grouping (empty label = standalone container)
  g=$6; grp[row]=g;
  if (!(g in gcount)) { ng++; gname[ng]=g; if (g != "") has_compose=1 }
  gcount[g]++;
  if (g != "" && !(g in gpath)) { cf=$7; gsub(/,/, ", ", cf); gpath[g] = (cf != "" ? cf : $8) }

  # Break image into two lines only if tag length > 10
  img_full=$3;
  if (match(img_full, /:/)) {
    tag_part = substr(img_full, RSTART+1);
    if (length(tag_part) > 10) {
      img[row,1] = substr(img_full, 1, RSTART-1);
      img[row,2] = substr(img_full, RSTART); # keep colon
      img_lines[row] = 2;
    } else {
      img[row,1] = img_full;
      img[row,2] = "";
      img_lines[row] = 1;
    }
  } else {
    img[row,1] = img_full;
    img[row,2] = "";
    img_lines[row] = 1;
  }

  s=$4; h="";
  if (match(s, /\([^)]*\)/)) {
    h=substr(s,RSTART+1,RLENGTH-2);
    s1=substr(s,1,RSTART-1); s2=substr(s,RSTART+RLENGTH);
    gsub(/[[:space:]]+$/, "", s1); gsub(/^[[:space:]]+/, "", s2);
    s=(length(s1)&&length(s2))?s1" "s2:s1 s2;
  }
  if (h == "") h = "N/A";
  stat[row]=s; health[row]=h;

  # Colours and severity (0 ok, 1 warning, 2 problem) per container
  if (s ~ /^Up/ && s !~ /Paused/) { scode[row]="32"; sev=0; gup[g]++ }
  else if (s ~ /^(Exited|Dead)/)  { scode[row]="31"; sev=2 }
  else                            { scode[row]="33"; sev=1 }
  if (h == "healthy")                  { hcode[row]="32"; ghealthy[g]++ }
  else if (h == "unhealthy")           { hcode[row]="31"; gunhealthy[g]++; sev=2 }
  else if (h ~ /starting/)             { hcode[row]="33"; gstarting[g]++; sev=max(sev,1) }
  else if (h == "N/A")                 { hcode[row]="2" }
  gsev[g]=max(gsev[g]+0, sev);

  n=split($5,p,/, /); pc[row]=n;
  for(i=1;i<=n;i++){ ports[row,i]=p[i]; if(length(p[i])>w_ports) w_ports=length(p[i]) }

  for(l=1;l<=img_lines[row];l++) if(length(img[row,l])>w_img) w_img=length(img[row,l]);
  if(length($1)>w_id) w_id=length($1);
  if(length($2)>w_name) w_name=length($2);
  if(length(s)>w_stat) w_stat=length(s);
  if(length(h)>w_health) w_health=length(h);
}
END{
  sep = "+" rep(w_id+2,"-") "+" rep(w_name+2,"-") "+" rep(w_img+2,"-") "+" rep(w_stat+2,"-") "+" rep(w_health+2,"-") "+" rep(w_ports+2,"-") "+";
  hdr = sprintf("| %-*s | %-*s | %-*s | %-*s | %-*s | %-*s |", w_id, th_id, w_name, th_name, w_img, th_img, w_stat, th_stat, w_health, th_health, w_ports, th_ports);

  # Order groups: compose projects alphabetically, standalone containers last
  for(i=2;i<=ng;i++){
    k=gname[i];
    for(j=i-1; j>=1 && _gt(gname[j],k); j--) gname[j+1]=gname[j];
    gname[j+1]=k;
  }

  # Compact mode: still sorted by project, but one table and no titles
  grouped = has_compose && !compact;

  for(gi=1;gi<=ng;gi++){
    g=gname[gi];
    # One table per compose project, with a title line above it
    if (grouped) {
      if (gi > 1) print "";
      title = c("1", (g != "" ? g : "standalone"));
      if (g != "" && gpath[g] != "") title = title " " c("2", "(" gpath[g] ")");
      sum = (gup[g]+0) "/" gcount[g] " up";
      if (ghealthy[g])   sum = sum ", " ghealthy[g] " healthy";
      if (gstarting[g])  sum = sum ", " c("33", gstarting[g] " starting");
      if (gunhealthy[g]) sum = sum ", " c("31", gunhealthy[g] " unhealthy");
      dot = color ? c(gsev[g]==2 ? "31" : (gsev[g]==1 ? "33" : "32"), "\342\227\217") " " : "";
      print dot title " - " sum;
    }
    if (gi == 1 || grouped) { print sep; print hdr; print sep }
    for(r=1;r<=row;r++){
      if (grp[r] != g) continue;
      max_lines = (img_lines[r] > pc[r] ? img_lines[r] : pc[r]);
      if (max_lines < 1) max_lines = 1;
      for(line=1; line<=max_lines; line++){
        printf "| %-*s | %-*s | %-*s | %s | %s | %-*s |\n",
          w_id, (line==1?id[r]:""),
          w_name, (line==1?name[r]:""),
          w_img, (line<=img_lines[r]?img[r,line]:""),
          cell(scode[r], w_stat, (line==1?stat[r]:"")),
          cell(hcode[r], w_health, (line==1?health[r]:"")),
          w_ports, (line<=pc[r]?ports[r,line]:"");
      }
      print sep;
    }
  }
}'
}

_dpsa_help() {
  cat <<'EOF'
dpsa - docker ps -a as a readable table, grouped by Compose project

Usage:
  dpsa            one table per Compose project (title shows compose file and status)
  dpsa c          compact: a single table, rows still sorted by Compose project
  dpsa N          live view, refresh every N seconds (needs watch)
  dpsa c N        compact live view (arguments can be in any order)
  dpsa -h         show this help (also --help, help)

Colours are used only on a terminal. Set NO_COLOR=1 to turn them off.
EOF
}

dpsa() {
  local interval="" compact=""
  local arg
  for arg in "$@"; do
    case "$arg" in
      -h|--help|help) _dpsa_help; return 0 ;;
      c|-c|compact|--compact) compact=1 ;;
      *)
        if [[ "$arg" =~ ^[0-9]+$ && "$arg" -gt 0 ]]; then
          interval="$arg"
        else
          echo -e "\033[31mError:\033[0m unknown argument '$arg'" >&2
          _dpsa_help >&2
          return 2
        fi ;;
    esac
  done

  _check_deps "$interval" || return 1
  if [[ -n "$interval" ]]; then
    INTERVAL="$interval" DPSA_COMPACT="$compact" DPSA_COLOR=1 watch -c -n "$interval" -t bash -c "_dpsa_table"
  else
    DPSA_COMPACT="$compact" _dpsa_table
  fi
}

export -f dpsa
export -f _dpsa_table
