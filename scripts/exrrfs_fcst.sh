#!/usr/bin/env bash
# shellcheck disable=SC1091,SC2153,SC2154,SC2034
declare -rx PS4='+${SECONDS}s $(basename ${BASH_SOURCE[0]:-${FUNCNAME[0]:-"Unknown"}})[${LINENO}]: '
set -x
cpreq=${cpreq:-cpreq}
prefix=${EXTRN_MDL_SOURCE%_NCO} # remove the trailing '_NCO' if any
cd "${DATA}" || exit 1
#
dt=${FCST_DT:-60}
substeps=${FCST_SUBSTEPS:-2}
radt=${FCST_RADT:-30}
config_gfl_sub3d=${FCST_GFL_SUB3D:-0}
#
# find forecst length for this cycle
#
fcst_len_hrs_cycles=${FCST_LEN_HRS_CYCLES:-"01 01"}
fcst_len_hrs_thiscyc=$("${USHrrfs}/find_fcst_length.sh" "${fcst_len_hrs_cycles}" "${cyc}" )
echo "forecast length for this cycle is ${fcst_len_hrs_thiscyc}"
#
# ========================================================================================
# FCST_MODEL=ufs_mpas: UFS Weather Model with the MPAS dynamical core and CCPP physics
# (UFS-MPAS, APP=ATMMPAS). Runs ufs_model.x and exits; the stock MPAS forecast
# (atmosphere_model.x) follows below this block.
#
# Inputs are the same ones the MPAS forecast uses (init.nc or mpasout.nc from prep_ic, and
# lbc.*.nc), adapted to what UFSATM expects:
#   - cold start (init.nc from prep_ic): mesh + state + surface fields are read from ONE file
#     (ic_filename), so the mesh fields kept in ${MESH_NAME}.invariant.nc are appended to a
#     copy of init.nc
#   - warm start (mpasout.nc from prep_ic, DO_CYC=true): ic_filename is a copy of mpasout.nc
#     with the invariant (mesh + static surface) fields appended, and atmos_model_nml sets
#     warm_start=.true. so UFSATM also reads mpasout.nc as the cycled state and initializes
#     the CCPP physics as a restart
#   - mpasout.*.nc (da_state stream) is written at the MPASOUT_TIMELEVELS/MPASOUT_INTERVAL
#     hours (via model_configure:mpasout_fh) for the next cycle, and save_for_next copies it
#   - lateral boundaries come from atmos_model_nml:lbc_filename: by default ONE multi-record
#     file made by concatenating the hourly lbc.*.nc files along Time; with
#     UFS_LBC_FILE_LIST=true the list of hourly files itself (needs a UFSATM whose
#     lbc_filename accepts a list of files)
#   - MPAS and CCPP settings come from input.nml, run length/output times from
#     model_configure, and the ESMF/PIO layout from ufs.configure
#   - diag_phys.*.nc is written into the umbrella as diag.*.nc, and *.done markers are
#     created as files complete so downstream tasks can use their usual datadeps
# ========================================================================================
if [[ "${FCST_MODEL:-mpas}" == "ufs_mpas" ]]; then
  export OMP_NUM_THREADS=1
  #
  # ----------------------------------------------------------------------------------------
  # settings
  # ----------------------------------------------------------------------------------------
  dt_dyn=${dt}
  dt_atmos=${UFS_DT_ATMOS:-${dt}}       # physics time step (s); multiple of dt
  radt_sec=$(( 10#${radt} * 60 ))
  ccpp_suite=${UFS_CCPP_SUITE:-MPAS_RRFSv2_alpha}
  lsm_scheme=${LSM_SCHEME:-sf_ruc}
  nsoillevels=${NSOIL_LEVELS:-9}
  do_sppt=${DO_SPPT:-false}
  do_sppt=".${do_sppt,,}."
  ufs_debug=".${UFS_DEBUG:-false}."
  ufs_debug=${ufs_debug,,}
  blocksize=${UFS_BLOCKSIZE:-32}
  pio_typename=${UFS_PIO_TYPENAME:-PNETCDF}
  pio_netcdf_format=${UFS_PIO_NETCDF_FORMAT:-64BIT_DATA}  # CDF5, same as the MPAS streams
  pio_num_iotasks=${NODES}
  pio_stride=${PPN}
  last_pet=$(( NTASKS - 1 ))

  if (( 10#${dt_atmos} % 10#${dt_dyn} != 0 )); then
    echo "FATAL ERROR: UFS_DT_ATMOS (${dt_atmos}) must be a multiple of FCST_DT (${dt_dyn})"
    err_exit
  fi
  if (( radt_sec % 10#${dt_atmos} != 0 )); then
    echo "FATAL ERROR: FCST_RADT (${radt_sec}s) must be a multiple of the physics step (${dt_atmos}s)"
    err_exit
  fi
  if [[ "${lsm_scheme}" != "sf_ruc" ]]; then
    echo "FATAL ERROR: ${ccpp_suite} uses RUC LSM; LSM_SCHEME=${lsm_scheme} is not supported with FCST_MODEL=ufs_mpas"
    err_exit
  fi
  if [[ "${FCST_CONVECTION_SCHEME^^}" == "TRUE" ]]; then
    echo "WARNING: FCST_CONVECTION_SCHEME=true is ignored; convection is set by the CCPP suite (${ccpp_suite})"
  fi
  if [[ "${DO_CHEMISTRY^^}" == "TRUE" ]]; then
    echo "FATAL ERROR: DO_CHEMISTRY is not supported with FCST_MODEL=ufs_mpas"
    err_exit
  fi
  if [[ "${DO_MODEL_SOUNDINGS^^}" == "TRUE" ]]; then
    echo "WARNING: DO_MODEL_SOUNDINGS=true is ignored; UFS-MPAS does not write model soundings"
  fi
  for cmd in ncks ncdump; do
    if ! command -v "${cmd}" > /dev/null; then
      echo "FATAL ERROR: ${cmd} not found; load nco/netcdf in the fcst task environment"
      err_exit
    fi
  done
  #
  # forecast length for this cycle (found above), as an integer
  #
  fcst_len_hrs_thiscyc=$(( 10#${fcst_len_hrs_thiscyc} ))
  if (( fcst_len_hrs_thiscyc < 1 )); then
    echo "FATAL ERROR: FCST_MODEL=ufs_mpas needs a forecast length of at least 1h"
    err_exit
  fi
  #
  # ----------------------------------------------------------------------------------------
  # initial conditions
  #   cold start: init.nc   + invariant mesh fields -> ic.nc
  #   warm start: mpasout.nc + invariant mesh/static fields -> ic.nc, and mpasout.nc itself is
  #               read as the warm-start state (atmos_model_nml:warm_start)
  # ----------------------------------------------------------------------------------------
  if [[ -r "${UMBRELLA_PREP_IC_DATA}/init.nc" ]]; then
    START_TYPE=cold
    ic_source=${UMBRELLA_PREP_IC_DATA}/init.nc
    warm_start=.false.
  elif [[ -r "${UMBRELLA_PREP_IC_DATA}/mpasout.nc" ]]; then
    START_TYPE=warm
    ic_source=${UMBRELLA_PREP_IC_DATA}/mpasout.nc
    warm_start=.true.
  else
    echo "FATAL ERROR: neither init.nc nor mpasout.nc found in ${UMBRELLA_PREP_IC_DATA}"
    err_exit
  fi
  echo "this cycle is a ${START_TYPE} start from ${ic_source}"
  warm_start_filename=mpasout.nc
  if [[ "${START_TYPE}" == "warm" ]]; then
    ln -snf "${ic_source}" "${warm_start_filename}"
  fi
  zeta_levels=${EXPDIR}/config/ZETA_LEVELS.txt
  nlevel=$(wc -l < "${zeta_levels}")
  invariant=${FIXrrfs}/${MESH_NAME}/${MESH_NAME}.invariant.nc_L${nlevel}_${prefix}
  ic_filename=ic.nc
  cp -L "${ic_source}" "${ic_filename}" || err_exit
  if [[ "${START_TYPE}" == "warm" ]] && [[ ! -r "${invariant}" ]]; then
    echo "FATAL ERROR: ${invariant} is needed for a warm start (mesh and static surface fields)"
    err_exit
  fi

  list_vars() { # list the variable names of a netCDF file, one per line
    ncdump -h "$1" | sed -n '/^variables:/,/^\(\/\/ global\|data:\)/p' | \
      sed -n 's/^\s*[a-z0-9]\+ \([A-Za-z0-9_]\+\)\s*\((.*)\)\?\s*;\s*$/\1/p' | sort -u
  }
  list_vars "${ic_filename}" > vars_init.txt
  if [[ -r "${invariant}" ]]; then
    list_vars "${invariant}" > vars_invariant.txt
    missing=$(comm -13 vars_init.txt vars_invariant.txt | paste -sd,)
    if [[ -n "${missing}" ]]; then
      echo "appending invariant fields to ${ic_filename}: ${missing}"
      ncks -A -v "${missing}" "${invariant}" "${ic_filename}" || err_exit
    fi
  else
    echo "WARNING: ${invariant} not found; assuming init.nc already carries the mesh fields"
  fi
  #
  # check the fields UFSATM needs; it silently skips any variable it cannot find
  #
  list_vars "${ic_filename}" > vars_ic.txt
  required="latCell lonCell latEdge lonEdge latVertex lonVertex xCell yCell zCell \
    nEdgesOnCell cellsOnCell edgesOnCell verticesOnCell cellsOnEdge verticesOnEdge \
    edgesOnEdge nEdgesOnEdge weightsOnEdge cellsOnVertex edgesOnVertex indexToCellID \
    areaCell dcEdge dvEdge angleEdge zgrid zz rdzw rdzu fzm fzp bdyMaskCell \
    u w theta rho rho_base theta_base qv xtime \
    ter xland landmask skintemp tmn tslb smois sh2o ivgtyp isltyp vegfra sst seaice xice"
  missing=""
  for v in ${required}; do
    grep -qx "${v}" vars_ic.txt || missing="${missing} ${v}"
  done
  if [[ -n "${missing}" ]]; then
    echo "FATAL ERROR: ${ic_filename} is missing fields required by UFS-MPAS:${missing}"
    err_exit
  fi
  #
  # ----------------------------------------------------------------------------------------
  # lateral boundary conditions: lbc.*.nc -> lbc.nc (one file, multiple Time records)
  # ----------------------------------------------------------------------------------------
  if [[ "${MESH_NAME}" == global* ]]; then
    regional=.false.
    lbc_filename_nml="'none'"
  else
    regional=.true.
    lbc_filename=lbc.nc
    lbc_filename_nml="'${lbc_filename}'"
    lbc_interval=${LBC_INTERVAL:-3}
    lbc_files=()
    for fhr in $(seq 0 "$(( 10#${lbc_interval} ))" "${fcst_len_hrs_thiscyc}"); do
      CDATEp=$( ${NDATE} "${fhr}" "${CDATE}" )
      timestr=$(date -d "${CDATEp:0:8} ${CDATEp:8:2}" +%Y-%m-%d_%H.%M.%S)
      lbc_files+=("${UMBRELLA_PREP_LBC_DATA}/lbc.${timestr}.nc")
    done
    # the LBC window must cover the end of the forecast
    if (( fcst_len_hrs_thiscyc % 10#${lbc_interval} != 0 )); then
      CDATEp=$( ${NDATE} "$(( (fcst_len_hrs_thiscyc / 10#${lbc_interval} + 1) * 10#${lbc_interval} ))" "${CDATE}" )
      timestr=$(date -d "${CDATEp:0:8} ${CDATEp:8:2}" +%Y-%m-%d_%H.%M.%S)
      lbc_files+=("${UMBRELLA_PREP_LBC_DATA}/lbc.${timestr}.nc")
    fi
    for f in "${lbc_files[@]}"; do
      if [[ ! -s "${f}" ]]; then
        echo "FATAL ERROR: LBC file not found: ${f}"
        err_exit
      fi
    done
    if [[ "${UFS_LBC_FILE_LIST^^}" == "TRUE" ]]; then
      # UFSATM reads the hourly files directly: lbc_filename = 'lbc.<t0>.nc', 'lbc.<t1>.nc', ...
      lbc_filename_nml=""
      for f in "${lbc_files[@]}"; do
        ln -snf "${f}" .
        [[ -n "${lbc_filename_nml}" ]] && lbc_filename_nml+=$',\n                 '
        lbc_filename_nml+="'$(basename "${f}")'"
      done
    else
      if ! command -v ncrcat > /dev/null; then
        echo "FATAL ERROR: ncrcat not found; load nco or set UFS_LBC_FILE_LIST=true"
        err_exit
      fi
      ncrcat -O "${lbc_files[@]}" "${lbc_filename}" || err_exit
    fi
  fi
  #
  # ----------------------------------------------------------------------------------------
  # fix files
  # ----------------------------------------------------------------------------------------
  # lookup tables shared with the MPAS forecast (LANDUSE.TBL, GENPARM.TBL, TEMPO tables, ...)
  ln -snf "${FIXrrfs}/physics/${PHYSICS_SUITE}"/* .
  # CCPP fix files from the UFS regression-test input data
  ufs_input=${UFS_INPUTDATA_ROOT}
  if [[ ! -d "${ufs_input}/FV3_fix" ]]; then
    echo "FATAL ERROR: UFS_INPUTDATA_ROOT=${ufs_input} does not contain FV3_fix"
    err_exit
  fi
  find "${ufs_input}/FV3_fix" -maxdepth 1 -type f -exec ln -snf {} . \;     # radiation, photochemistry, co2monthlycyc
  ln -snf "${ufs_input}/FV3_fix/fix_co2_proj"/* .                            # co2historicaldata_YYYY.txt (ico2=2)
  for mm in 01 02 03 04 05 06 07 08 09 10 11 12; do                           # MERRA2 aerosol climatology (iaer=1011)
    ln -snf "${ufs_input}/FV3_input_data_INCCN_aeroclim/MERRA2_y14_24/merra2_1423_${mm}.nc" "aeroclim.m${mm}.nc"
  done
  luts=${ufs_input}/FV3_input_data_INCCN_aeroclim/aer_data/LUTS
  ln -snf "${luts}/optics_BC.v1_3.dat"  optics_BC.dat
  ln -snf "${luts}/optics_OC.v1_3.dat"  optics_OC.dat
  ln -snf "${luts}/optics_DU.v15_3.dat" optics_DU.dat
  ln -snf "${luts}/optics_SS.v3_3.dat"  optics_SS.dat
  ln -snf "${luts}/optics_SU.v1_3.dat"  optics_SU.dat
  ln -snf "${ufs_input}/FV3_input_data_TEMPO"/* .                             # TEMPO lookup tables (imp_physics=88)
  # orography statistics for the GSL drag suite
  oro_filename=ugwp_oro_data.nc
  ln -snf "${FIXrrfs}/${MESH_NAME}/${MESH_NAME}.ugwp_oro_data.nc" "${oro_filename}"
  # mesh decomposition
  mkdir -p graphinfo
  ln -snf "${FIXrrfs}/${MESH_NAME}"/graphinfo/* graphinfo/
  if [[ ! -s "graphinfo/${MESH_NAME}.graph.info.part.${NTASKS}" ]]; then
    echo "FATAL ERROR: graphinfo/${MESH_NAME}.graph.info.part.${NTASKS} not found; NODES_FCST must match an available partition"
    err_exit
  fi
  # NUOPC field dictionary, read by the UFS driver at startup
  fd_ufs=${UFS_FD_YAML:-${HOMErrfs}/sorc/ufs-weather-model/tests/parm/fd_ufs.yaml}
  if [[ ! -s "${fd_ufs}" ]]; then
    echo "FATAL ERROR: NUOPC field dictionary ${fd_ufs} not found"
    err_exit
  fi
  ${cpreq} "${fd_ufs}" fd_ufs.yaml
  # advected constituents
  ${cpreq} "${UFS_CONSTITUENTS_XML:-${PARMrrfs}/ufs_mpas/constituents.xml}" constituents.xml
  # optional stream_list files (a missing file means "write every available field")
  stream_list_history=none
  stream_list_diag=none
  stream_list_restart=none
  if [[ -n "${UFS_STREAM_LIST_DIR}" ]]; then
    for s in output diag_phys restart da_state; do
      if [[ -s "${UFS_STREAM_LIST_DIR}/stream_list.atmosphere.${s}" ]]; then
        ${cpreq} "${UFS_STREAM_LIST_DIR}/stream_list.atmosphere.${s}" .
      fi
    done
    [[ -s stream_list.atmosphere.output ]] && stream_list_history=stream_list.atmosphere.output
    [[ -s stream_list.atmosphere.diag_phys ]] && stream_list_diag=stream_list.atmosphere.diag_phys
    [[ -s stream_list.atmosphere.restart ]] && stream_list_restart=stream_list.atmosphere.restart
  fi
  # mpasout (da_state) fields: written for the next cycle and read back for a warm start, so
  # both forecasts must use the same list. The default is the set stock MPAS writes for hrrrv5.
  if [[ ! -s stream_list.atmosphere.da_state ]]; then
    ${cpreq} "${PARMrrfs}/ufs_mpas/stream_list.atmosphere.da_state" . || err_exit
  fi
  stream_list_mpasout=stream_list.atmosphere.da_state
  #
  # ----------------------------------------------------------------------------------------
  # output times
  # UFS-MPAS writes history/diag_phys at the forecast hours listed in output_fh, which
  # always starts with 0 (f000). This needs a UFSATM that writes output before the first
  # step; older builds never match hour 0, and the unmatched 0 blocks all later output.
  # ----------------------------------------------------------------------------------------
  history_interval=${HISTORY_INTERVAL:-1}
  if [[ "${history_interval,,}" == "none" ]]; then
    output_hrs=("${fcst_len_hrs_thiscyc}")
  else
    read -ra output_hrs <<< "$(seq "$(( 10#${history_interval%%:*} ))" "$(( 10#${history_interval%%:*} ))" "${fcst_len_hrs_thiscyc}" | paste -sd ' ')"
    if (( ${#output_hrs[@]} == 0 )); then
      output_hrs=("${fcst_len_hrs_thiscyc}")
    fi
  fi
  output_hrs=(0 "${output_hrs[@]}")
  output_fh="${output_hrs[*]}"
  restart_interval=${RESTART_INTERVAL:-none}
  if [[ "${restart_interval,,}" == "none" ]]; then
    restart_fh=${fcst_len_hrs_thiscyc}  # UFSATM needs at least one restart time; write it at the end
  else
    restart_fh=$(seq "$(( 10#${restart_interval%%:*} ))" "$(( 10#${restart_interval%%:*} ))" "${fcst_len_hrs_thiscyc}" | paste -sd ' ')
    [[ -z "${restart_fh}" ]] && restart_fh=${fcst_len_hrs_thiscyc}
  fi
  #
  # mpasout (cycling) times: MPASOUT_TIMELEVELS (hours) has priority over MPASOUT_INTERVAL.
  # Hour 0 is skipped (it is the initial state, which stock MPAS does not write when cycling).
  #
  mpasout_interval=${MPASOUT_INTERVAL:-none}
  mpasout_hrs=()
  if [[ -n "${MPASOUT_TIMELEVELS}" ]]; then
    read -ra mpasout_req <<< "${MPASOUT_TIMELEVELS}"
  elif [[ "${mpasout_interval,,}" != "none" ]]; then
    read -ra mpasout_req <<< "$(seq "$(( 10#${mpasout_interval%%:*} ))" "$(( 10#${mpasout_interval%%:*} ))" "${fcst_len_hrs_thiscyc}" | paste -sd ' ')"
  fi
  for fhr in "${mpasout_req[@]}"; do
    if [[ ! "${fhr}" =~ ^[0-9]+$ ]]; then
      echo "WARNING: mpasout time '${fhr}' is not a whole hour; UFS-MPAS writes mpasout at whole hours only, skipping"
      continue
    fi
    fhr=$(( 10#${fhr} ))
    (( fhr > 0 && fhr <= fcst_len_hrs_thiscyc )) && mpasout_hrs+=("${fhr}")
  done
  if (( ${#mpasout_hrs[@]} > 0 )); then
    mpasout_fh_line="mpasout_fh:              ${mpasout_hrs[*]}"
  else
    mpasout_fh_line=""
  fi
  syear=${CDATE:0:4}
  smonth=${CDATE:4:2}
  sday=${CDATE:6:2}
  shour=${CDATE:8:2}
  fhzero=${UFS_FHZERO:-${history_interval%%:*}}
  [[ "${fhzero,,}" == "none" ]] && fhzero=${fcst_len_hrs_thiscyc}
  #
  # ----------------------------------------------------------------------------------------
  # generate input.nml, model_configure and ufs.configure on the fly
  # ----------------------------------------------------------------------------------------
  for f in input.nml model_configure ufs.configure; do
    file_content=$(< "${PARMrrfs}/ufs_mpas/${f}")
    eval "echo \"${file_content}\"" > "${f}"
  done
  #
  # ----------------------------------------------------------------------------------------
  # prelink output files to the umbrella directory
  # history.<t>.nc   -> ${UMBRELLA_FCST_DATA}/history.<t>.nc
  # diag_phys.<t>.nc -> ${UMBRELLA_FCST_DATA}/diag.<t>.nc   (name downstream tasks expect)
  # ----------------------------------------------------------------------------------------
  timestrs=()
  for fhr in "${output_hrs[@]}"; do
    CDATEp=$( ${NDATE} "${fhr}" "${CDATE}" )
    timestr=$(date -d "${CDATEp:0:8} ${CDATEp:8:2}" +%Y-%m-%d_%H.%M.%S)
    timestrs+=("${timestr}")
    rm -f "${UMBRELLA_FCST_DATA}/history.${timestr}.nc"{,.done} "${UMBRELLA_FCST_DATA}/diag.${timestr}.nc"{,.done}
    ln -snf "${UMBRELLA_FCST_DATA}/history.${timestr}.nc" "history.${timestr}.nc"
    ln -snf "${UMBRELLA_FCST_DATA}/diag.${timestr}.nc" "diag_phys.${timestr}.nc"
  done
  # mpasout.<t>.nc -> ${UMBRELLA_FCST_DATA}/mpasout.<t>.nc  (save_for_next waits for .done)
  mpasout_timestrs=()
  for fhr in "${mpasout_hrs[@]}"; do
    CDATEp=$( ${NDATE} "${fhr}" "${CDATE}" )
    timestr=$(date -d "${CDATEp:0:8} ${CDATEp:8:2}" +%Y-%m-%d_%H.%M.%S)
    mpasout_timestrs+=("${timestr}")
    rm -f "${UMBRELLA_FCST_DATA}/mpasout.${timestr}.nc"{,.done}
    ln -snf "${UMBRELLA_FCST_DATA}/mpasout.${timestr}.nc" "mpasout.${timestr}.nc"
  done

  mark_done() { # $1=timestr; touch .done markers for completed outputs at that time
    local t=$1
    for f in "history.${t}.nc" "diag.${t}.nc" "mpasout.${t}.nc"; do
      if [[ -s "${UMBRELLA_FCST_DATA}/${f}" && ! -e "${UMBRELLA_FCST_DATA}/${f}.done" ]]; then
        touch "${UMBRELLA_FCST_DATA}/${f}.done"
        echo "$(date -u +%H:%M:%S) ${f} complete"
      fi
    done
  }

  # all output times (history and mpasout), sorted; the timestamps sort chronologically
  mapfile -t all_timestrs < <(printf '%s\n' "${timestrs[@]}" "${mpasout_timestrs[@]}" | sort -u)

  watch_outputs() { # an output time is complete once any output at a later time has started
    local i n=${#all_timestrs[@]}
    local -a done_flags
    set +x  # keep the polling loop out of the job log
    while kill -0 "${model_pid}" 2> /dev/null; do
      for (( i=0; i < n-1; i++ )); do
        if [[ -z "${done_flags[i]}" ]] && \
           [[ -e "${UMBRELLA_FCST_DATA}/history.${all_timestrs[i+1]}.nc" || \
              -e "${UMBRELLA_FCST_DATA}/mpasout.${all_timestrs[i+1]}.nc" ]]; then
          mark_done "${all_timestrs[i]}"
          done_flags[i]=1
        fi
      done
      sleep 30
    done
  }
  #
  # ----------------------------------------------------------------------------------------
  # run UFS-MPAS
  # ----------------------------------------------------------------------------------------
  source prep_step
  ${cpreq} "${EXECrrfs}"/ufs_model.x .
  ${MPI_RUN_CMD} ./ufs_model.x &
  model_pid=$!
  watch_outputs &
  watcher_pid=$!
  wait "${model_pid}"
  export err=$?
  kill "${watcher_pid}" 2> /dev/null
  wait "${watcher_pid}" 2> /dev/null
  #
  [[ -s ./mpas_out.log ]] && cat ./mpas_out.log
  if [[ -s ./mpas_err.log ]]; then
    echo "--- mpas_err.log ---"
    cat ./mpas_err.log
  fi
  #
  # UFSATM may "stop" with exit code 0 on fatal errors, so also check the outputs
  #
  num_missing=0
  for t in "${timestrs[@]}"; do
    if [[ ! -s "${UMBRELLA_FCST_DATA}/history.${t}.nc" ]]; then
      echo "missing output: history.${t}.nc"
      num_missing=$(( num_missing + 1 ))
    fi
  done
  for t in "${mpasout_timestrs[@]}"; do
    if [[ ! -s "${UMBRELLA_FCST_DATA}/mpasout.${t}.nc" ]]; then
      echo "missing output: mpasout.${t}.nc"
      num_missing=$(( num_missing + 1 ))
    fi
  done
  if (( err != 0 )) || (( num_missing > 0 )) || grep -q "CRITICAL ERROR" ./mpas_err.log 2> /dev/null; then
    echo "FATAL ERROR: UFS-MPAS forecast failed (exit code ${err}, ${num_missing} missing history/mpasout files)"
    err=1
    err_chk
  fi
  for t in "${all_timestrs[@]}"; do
    mark_done "${t}"
  done
  #
  # save logs and run-time configuration
  #
  outdir=${COMOUT}/fcst/${WGF}${MEMDIR}
  mkdir -p "${outdir}"
  for f in mpas_out.log input.nml model_configure ufs.configure constituents.xml stream_list.atmosphere.da_state; do
    [[ -e "${DATA}/${f}" ]] && cp "${DATA}/${f}" "${outdir}/"
  done
  # the cycling mpasout is copied by the save_for_next task; copy others on request
  if [[ -n "${MPASOUT_SAVE2COM_HRS}" ]]; then
    read -ra array <<< "${MPASOUT_SAVE2COM_HRS}"
    for fhr in "${array[@]}"; do
      CDATEp=$( ${NDATE} "${fhr}" "${CDATE}" )
      timestr=$(date -d "${CDATEp:0:8} ${CDATEp:8:2}" +%Y-%m-%d_%H.%M.%S)
      mpasout_file=${UMBRELLA_FCST_DATA}/mpasout.${timestr}.nc
      if [[ -s ${mpasout_file} ]]; then
        ${cpreq} "${mpasout_file}" "${outdir}/"
      else
        echo "WARNING: mpasout_file not found - ${mpasout_file}"
      fi
    done
  fi
  exit 0
fi
#
# ========================================================================================
# FCST_MODEL=mpas (default): MPAS forecast with atmosphere_model.x
# ========================================================================================
#
# determine whether to begin new cycles
#
if [[ -r "${UMBRELLA_PREP_IC_DATA}/init.nc" ]]; then
  ln -snf "${UMBRELLA_PREP_IC_DATA}/init.nc" init.nc
  START_TYPE='cold'
  do_DAcycling='false'
else
  timestr=$(date -d "${CDATE:0:8} ${CDATE:8:2}" +%Y-%m-%d_%H.%M.%S)
  ln -snf "${UMBRELLA_PREP_IC_DATA}/mpasout.nc" "${UMBRELLA_FCST_DATA}/mpasout.${timestr}.nc"
  START_TYPE='warm'
  do_DAcycling='true'
fi

#
#  link bdy and fix files
#
ln -snf "${UMBRELLA_PREP_LBC_DATA}"/lbc*.nc .

ln -snf "${FIXrrfs}/physics/${PHYSICS_SUITE}"/* .
ln -snf "${FIXrrfs}/${MESH_NAME}/${MESH_NAME}.ugwp_oro_data.nc" ./ugwp_oro_data.nc
zeta_levels=${EXPDIR}/config/ZETA_LEVELS.txt
nlevel=$(wc -l < "${zeta_levels}")
ln -snf "${FIXrrfs}/${MESH_NAME}/${MESH_NAME}.invariant.nc_L${nlevel}_${prefix}" ./invariant.nc
mkdir -p graphinfo stream_list
ln -snf "${FIXrrfs}/${MESH_NAME}"/graphinfo/* graphinfo/
${cpreq} "${FIXrrfs}/stream_list/${PHYSICS_SUITE}"/* stream_list/

# generate the namelist on the fly
# do_restart already defined in the above
start_time=$(date -d "${CDATE:0:8} ${CDATE:8:2}" +%Y-%m-%d_%H:%M:%S)
run_duration=${fcst_len_hrs_thiscyc:-1}:00:00
physics_suite=${PHYSICS_SUITE:-'mesoscale_reference'}
lsm_scheme=${LSM_SCHEME:-'sf_ruc'}
nsoillevels=${NSOIL_LEVELS:-9}
jedi_da=true #true
do_sppt=${DO_SPPT:-'false'}
if [[ "${DO_MODEL_SOUNDINGS:-FALSE}" == "TRUE" ]] && [[ "${DO_SPINUP:-FALSE}" == "FALSE" ]];  then
  ${cpreq} "${FIXrrfs}/model_sounding/sounding_locations.txt" .
  sounding_interval='1:00:00'    # soundings every hour
else
  sounding_interval='none'
fi

pio_num_iotasks=${NODES}
pio_stride=${PPN}
file_content=$(< "${PARMrrfs}/${physics_suite}/namelist.atmosphere") # read in all content
eval "echo \"${file_content}\"" > namelist.atmosphere

if [[ "${FCST_CONVECTION_SCHEME^^}" == "TRUE" ]]; then
  sed -i -e "s/    config_physics_suite = 'hrrrv5'/\
    config_physics_suite = 'hrrrv5'\n\
    config_convection_scheme = 'cu_ntiedtke'\n\
    config_gfl_sub3d = 1/" namelist.atmosphere
fi

# generate the streams file on the fly using sed as this file contains "filename_template='lbc.$Y-$M-$D_$h.$m.$s.nc'"
lbc_interval=${LBC_INTERVAL:-3}
restart_interval=${RESTART_INTERVAL:-none}
history_interval=${HISTORY_INTERVAL:-1}
diag_interval=${DIAG_INTERVAL:-${HISTORY_INTERVAL:-1}}
mpasout_interval=${MPASOUT_INTERVAL:-1}
[[ ${restart_interval} =~ ^[0-9]+$ ]] && restart_interval="${restart_interval}:00:00"
[[ ${history_interval} =~ ^[0-9]+$ ]] && history_interval="${history_interval}:00:00"
[[ ${diag_interval} =~ ^[0-9]+$ ]] && diag_interval="${diag_interval}:00:00"
[[ ${mpasout_interval} =~ ^[0-9]+$ ]] && mpasout_interval="${mpasout_interval}:00:00"
if [[ "${MPASOUT_TIMELEVELS}" != "" ]]; then # prioritize MPASOUT_TIMELEVELS
  mpasout_replacement="s|output_interval=\"@mpasout_interval@\"|output_timelevels=\"${MPASOUT_TIMELEVELS}\"|"
else
  mpasout_replacement="s/@mpasout_interval@/${mpasout_interval}/"
fi
if [[ "${DIAG_TIMELEVELS}" != "" ]]; then # prioritize DIAG_TIMELEVELS
  diag_replacement="s|output_interval=\"@diag_interval@\"|output_timelevels=\"${DIAG_TIMELEVELS}\"|"
else
  diag_replacement="s/@diag_interval@/${diag_interval}/"
fi
sed -e "s/@restart_interval@/${restart_interval}/" -e "s/@history_interval@/${history_interval}/" \
    -e "${diag_replacement}" -e "s/@lbc_interval@/${lbc_interval}/" \
    -e "${mpasout_replacement}"  "${PARMrrfs}"/streams.atmosphere  > streams.atmosphere
#
if [[ "${mpasout_interval,,}" == "none" ]]; then  # remove the da_state stream for coldstart only forecasts
  sed -i '/<stream name="da_state"/,/<\/stream>/d' streams.atmosphere
fi
#
# chemistry related processing
if [[ "${DO_CHEMISTRY^^}" == "TRUE" ]]; then
  source "${USHrrfs}"/chem_fcst.sh
fi
#
# prelink the history files to umbrella
if [[ "${history_interval,,}" != "none" ]]; then
  history_all=$(seq 0 $((10#${history_interval%%:*})) $((10#${fcst_len_hrs_thiscyc} )) )
  for fhr in ${history_all}; do
    CDATEp=$( ${NDATE} "${fhr}" "${CDATE}" )
    timestr=$(date -d "${CDATEp:0:8} ${CDATEp:8:2}" +%Y-%m-%d_%H.%M.%S)
    if [[ "${DO_SPINUP:-FALSE}" != "TRUE" ]];  then
      ln -snf "${UMBRELLA_FCST_DATA}/history.${timestr}.nc" "${DATA}/"
      ln -snf "${UMBRELLA_FCST_DATA}/history.${timestr}.nc.done" "${DATA}/"
    fi
  done
fi

# prelink the diag files to umbrella
if [[ "${DIAG_TIMELEVELS}" != "" ]]; then # prioritize DIAG_TIMELEVELS
  if [[ "${DIAG_TIMELEVELS}" == *1-999* ]]; then  # special treatment for hourly cycling only
    read -ra diag_all <<< "$(seq 1 1 $((10#${fcst_len_hrs_thiscyc} )) | paste -sd ' ')"
    head_levels="${DIAG_TIMELEVELS/ 1-999/}"
    read -ra diag_head <<< "${head_levels}"
    diag_all=("${diag_head[@]}" "${diag_all[@]}")
  else
    read -ra diag_all <<< "${DIAG_TIMELEVELS}"
  fi
elif [[ "${diag_interval,,}" != "none" ]]; then
  read -ra diag_all <<< "$(seq 0 $((10#${diag_interval%%:*})) $((10#${fcst_len_hrs_thiscyc} )) | paste -sd ' ')"
fi
# shellcheck disable=SC2068
for fhr in ${diag_all[@]}; do
  if [[ "${fhr}" == "${dt}"s* ]]; then  # only t=dt output, link it to t=0
    timestr=$( date -ud "${CDATE:0:8} ${CDATE:8:2} ${dt} seconds" +%Y-%m-%d_%H.%M.%S)
    timestr2=$(date -d "${CDATE:0:8} ${CDATE:8:2}" +%Y-%m-%d_%H.%M.%S)
    if [[ "${DIAG_TIMELEVELS}" == "0 ${dt}"s* ]]; then
      timestr2=${timestr}  # if output both t=0 and t=dt, don't link t=dt to t=0
    fi
    ln -snf "${UMBRELLA_FCST_DATA}/diag.${timestr2}.nc" "${DATA}/diag.${timestr}.nc"
    ln -snf "${UMBRELLA_FCST_DATA}/diag.${timestr2}.nc.done" "${DATA}/diag.${timestr}.nc.done"
  else
    CDATEp=$( ${NDATE} "${fhr}" "${CDATE}" )
    timestr=$(date -d "${CDATEp:0:8} ${CDATEp:8:2}" +%Y-%m-%d_%H.%M.%S)
    if [[ "${DO_SPINUP:-FALSE}" != "TRUE" ]];  then
      ln -snf "${UMBRELLA_FCST_DATA}/diag.${timestr}.nc" "${DATA}/"
      ln -snf "${UMBRELLA_FCST_DATA}/diag.${timestr}.nc.done" "${DATA}/"
    fi
  fi
done

# prelink the mpasout files to umbrella
if [[ "${MPASOUT_TIMELEVELS}" != "" ]]; then # prioritize MPASOUT_TIMELEVELS
  read -ra mpasout_all <<< "${MPASOUT_TIMELEVELS}"
elif [[ "${mpasout_interval,,}" != "none" ]]; then
  read -ra mpasout_all <<< "$(seq 0 $((10#${mpasout_interval%%:*})) $((10#${fcst_len_hrs_thiscyc} )) | paste -sd ' ')"
fi
# shellcheck disable=SC2068
for fhr in ${mpasout_all[@]}; do
  cur_hr=10#${fhr}
  max_hr=10#${fcst_len_hrs_thiscyc}
  if (( cur_hr <= max_hr )); then
    CDATEp=$( ${NDATE} "${fhr}" "${CDATE}" )
    timestr=$(date -d "${CDATEp:0:8} ${CDATEp:8:2}" +%Y-%m-%d_%H.%M.%S)
    ln -snf "${UMBRELLA_FCST_DATA}/mpasout.${timestr}.nc" "${DATA}/"
    ln -snf "${UMBRELLA_FCST_DATA}/mpasout.${timestr}.nc.done" "${DATA}/"
  fi
done

# run the MPAS model
source prep_step
${cpreq} "${EXECrrfs}"/atmosphere_model.x .
${MPI_RUN_CMD} ./atmosphere_model.x
export err=$?
err_chk
#
# saving log.atmosphere.0000.out
#
[[ -s ./log.atmosphere.0000.out ]] && cat ./log.atmosphere.0000.out
#
# double check status as sometimes atmosphere_model.x exit with 0 but there are still errors (log.atmosphere*err)
#
num_err_log=$(find ./log.atmosphere*.err 2>/dev/null | wc -l)
if (( "${num_err_log}" > 0 )) ; then
  echo "FATAL ERROR: MPAS model run failed"
  # saving err log info from the first err log file
  for f in ./log.atmosphere*.err; do [[ -s "${f}" ]] && echo "--- Saving err info from ${f} ---" && cat "${f}" && break; done
  err_exit
else
  # spinup cycles copy f001 mpasout to com/ directly, don't need the save_for_next task
  if [[ "${DO_SPINUP:-FALSE}" == "TRUE" ]];  then
    CDATEp=$( ${NDATE} 1 "${CDATE}" )
    timestr=$(date -d "${CDATEp:0:8} ${CDATEp:8:2}" +%Y-%m-%d_%H.%M.%S)
    ${cpreq} "${UMBRELLA_FCST_DATA}/mpasout.${timestr}.nc" "${COMOUT}/fcst_spinup/${WGF}${MEMDIR}"
    cp "${DATA}/log.atmosphere.0000.out" "${COMOUT}/fcst_spinup/${WGF}${MEMDIR}"
    cp "${DATA}/namelist.atmosphere" "${COMOUT}/fcst_spinup/${WGF}${MEMDIR}"
    cp "${DATA}/streams.atmosphere" "${COMOUT}/fcst_spinup/${WGF}${MEMDIR}"

  else # prod cycles, cycling mpasout is copied by the save_for_next task so that next cycle can start much earlier; other mpasout files can be copied when fcst completes
    ${cpreq} "${DATA}/log.atmosphere.0000.out" "${COMOUT}/fcst/${WGF}${MEMDIR}"
    cp "${DATA}/namelist.atmosphere" "${COMOUT}/fcst/${WGF}${MEMDIR}"
    cp "${DATA}/streams.atmosphere" "${COMOUT}/fcst/${WGF}${MEMDIR}"
    if [[ "${mpasout_interval,,}" != "none"  ]] && [[ -n "${MPASOUT_SAVE2COM_HRS}" ]]; then  # copy mpasout based on the $MPASOUT_SAVE2COM_HRS setting
      read -ra array <<< "${MPASOUT_SAVE2COM_HRS}"
      # shellcheck disable=SC2068
      for fhr in ${array[@]}; do
        CDATEp=$( ${NDATE} "${fhr}" "${CDATE}" )
        timestr=$(date -d "${CDATEp:0:8} ${CDATEp:8:2}" +%Y-%m-%d_%H.%M.%S)
        mpasout_file=${UMBRELLA_FCST_DATA}/mpasout.${timestr}.nc
        if [[ -s ${mpasout_file} ]]; then
          ${cpreq} "${mpasout_file}" "${COMOUT}/fcst/${WGF}${MEMDIR}"
        else
          echo "WARNING: mpasout_file not found - ${mpasout_file}"
        fi
      done
    fi
    if [[ "${DO_MODEL_SOUNDINGS}" == "TRUE" ]];  then
      mkdir soundings
      mapfile -t stations < <(awk '{print $3}' sounding_locations.txt)
      for station in "${stations[@]}"; do
        mkdir "soundings/${station}.${CDATE}"
        mv "${station}".*.snd "soundings/${station}.${CDATE}"
      done
      (
        cd soundings || exit 1
        tar -czf "soundings_${CDATE}.tar.gz" ./*."${CDATE}"
        ${cpreq} "soundings_${CDATE}.tar.gz" "${COMOUT}/fcst/${WGF}${MEMDIR}"
      )
    fi
  fi
  exit 0
fi
