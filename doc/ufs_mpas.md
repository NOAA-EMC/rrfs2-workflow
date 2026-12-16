# Running UFS-MPAS in wx-workflow

`FCST_MODEL=ufs_mpas` replaces `atmosphere_model.x` in the `fcst` task with the UFS Weather
Model built with the MPAS dynamical core and CCPP physics (`APP=ATMMPAS`), from
`sorc/ufs-weather-model` (dustinswales/ufs-weather-model, branch `feature/rrfsv2_workflow`).
Everything upstream of the forecast (ungrib, `init_atmosphere_model.x` ICs/LBCs, prep_ic,
prep_lbc) is unchanged.

## Build
```
cd sorc
./build.all noda ufs      # MPAS (still needed for ic/lbc), WPS, ... plus UFS-MPAS
# or, after a regular build:
./build.ufs
```
`build.ufs` checks out the submodule recursively, loads the UWM modulefile
`ufs_${MACHINE}.${UFS_COMPILER}`, builds with
`-DAPP=ATMMPAS -DCCPP_SUITES=${UFS_CCPP_SUITES:-MPAS_RRFSv2_alpha} -D32BIT=ON`, and installs
`exec/ufs_model.x` plus `exec/ufs_model.x.modulefile`. The fcst task loads that same
modulefile at run time (`workflow/sideload/launch.sh`).

`UFS_COMPILER` defaults to `gnu` where a GNU modulefile exists (hera, hercules, ursa, derecho),
the only combination the UWM ATMMPAS regression tests exercise, and to `intel` otherwise.
gaeac7 has no UWM modulefile.

## Run
Start from `workflow/exp/exp.conus12km_ufs_coldstartonly` (cold-start forecasts) or
`workflow/exp/exp.conus12km_ufs_cycling` (hourly cycling without DA) and run `setup_rocoto.py`
as usual.

### Cycling
With `DO_CYC=true`, cycles in `COLDSTART_CYCS` cold start from `init.nc` and every other cycle
warm starts from the previous cycle's `mpasout` file, through the usual `prep_ic` and
`save_for_next` tasks. This needs a UFSATM that writes `mpasout` (`model_configure: mpasout_fh`,
`atmos_model_nml: stream_list_mpasout`) and can warm start from it (`atmos_model_nml:
warm_start`, `warm_start_filename`).
- `mpasout` files are written at the `MPASOUT_TIMELEVELS` hours, or every `MPASOUT_INTERVAL`
  hours; hour 0 and non-whole hours are skipped. One of the two must be set when cycling.
- The fields written (and read back) are listed in `parm/ufs_mpas/stream_list.atmosphere.da_state`:
  the 176 fields stock MPAS writes for `hrrrv5`. Override it with
  `UFS_STREAM_LIST_DIR/stream_list.atmosphere.da_state`; the writing and the reading forecast must
  use the same list.
- `DO_IODA`/`DO_JEDI` are allowed with `DO_CYC=true` but untested with UFS-MPAS.

| Variable | Default | Meaning |
|---|---|---|
| `FCST_MODEL` | `mpas` | `ufs_mpas` selects UFS-MPAS |
| `UFS_CCPP_SUITE` | `MPAS_RRFSv2_alpha` | CCPP suite (must be compiled in) |
| `UFS_DT_ATMOS` | `FCST_DT` | physics step (s); multiple of `FCST_DT` (dycore step) |
| `UFS_INPUTDATA_ROOT` | per machine, `.../UFS-WM_RT/NEMSfv3gfs/input-data-20260617` | FV3_fix, MERRA2 aerosol, TEMPO tables |
| `UFS_CONSTITUENTS_XML` | `parm/ufs_mpas/constituents.xml` | advected tracers |
| `UFS_STREAM_LIST_DIR` | unset (write all fields; `da_state` from `parm/ufs_mpas`) | `stream_list.atmosphere.{output,diag_phys,restart,da_state}` |
| `UFS_FHZERO` | `HISTORY_INTERVAL` | bucket reset interval (h) |
| `UFS_PIO_TYPENAME`, `UFS_PIO_NETCDF_FORMAT` | `PNETCDF`, `64BIT_DATA` | output I/O |
| `UFS_MPAS_DO_POST` | `true` | run mpassit/upp (convective and hail diagnostics are placeholders for now) |
| `UFS_DEBUG` | `false` | UFSATM/CCPP debug prints |
| `UFS_LBC_FILE_LIST` | `false` | pass the hourly `lbc.*.nc` files to UFSATM as a list (`atmos_model_nml: lbc_filename = 'a.nc', 'b.nc', ...`) instead of concatenating them; needs a UFSATM whose `lbc_filename` accepts a list |

What `scripts/exrrfs_fcst.sh` does with `FCST_MODEL=ufs_mpas` (the UFS-MPAS block near the top of the script, which exits before the stock MPAS forecast part):
1. Copies `init.nc` (cold start) or `mpasout.nc` (warm start) from prep_ic to `ic.nc` and appends
   the fields from `${MESH_NAME}.invariant.nc_L${nlev}_${prefix}` that it lacks (mesh, and for a
   warm start the static surface fields), because UFSATM reads the mesh, state and surface fields
   from one file. It then checks the fields UFS-MPAS needs, because UFSATM skips missing variables
   without failing. For a warm start it also links `mpasout.nc` and sets `warm_start = .true.`, so
   UFSATM reads it as the cycled state and initializes the CCPP physics as a restart.
2. Collects the `lbc.*.nc` files covering the forecast. By default it concatenates them along
   `Time` into `lbc.nc` and sets `lbc_filename = 'lbc.nc'`. With `UFS_LBC_FILE_LIST=true` it links
   them and lists them, in time order, in `lbc_filename`.
3. Links fix files: `fix/physics/${PHYSICS_SUITE}` (LANDUSE.TBL, ...), UFS `FV3_fix`,
   `fix_co2_proj`, MERRA2 `aeroclim.mMM.nc` + optics LUTs, TEMPO tables, and the ugwp oro data.
4. Builds `input.nml`, `model_configure` and `ufs.configure` from `parm/ufs_mpas/`. The dynamics
   settings mirror `parm/hrrrv5/namelist.atmosphere`; the physics settings mirror UWM's
   `control_rrfs_mpas` regression test.
   model_configure` holds only the keys a UFS-MPAS build reads (start time, `dt_atmos`,
   `nhours_fcst`, `output_fh`, `restart_fh`, `mpasout_fh`);
5. Pre-links `history.<t>.nc`, `diag_phys.<t>.nc` and `mpasout.<t>.nc` into the umbrella
   directory as `history.<t>.nc` / `diag.<t>.nc` / `mpasout.<t>.nc`. A background watcher writes
   `*.done` markers as each output time completes; `save_for_next` waits for the `mpasout` one.
6. Fails the task if the exit code is non-zero, if any expected history or mpasout file is missing,
   or if `mpas_err.log` reports a critical error (UFSATM can `stop` with exit code 0).
7. Copies the `MPASOUT_SAVE2COM_HRS` mpasout files to COM (the cycling one is copied by
   `save_for_next`).

## Current limitations
- **Cycling without spinup or ensembles.** `config.base` forces `DO_SPINUP`, `DO_RADAR_REF`,
  `DO_NONVAR_CLOUD_ANA`, `DO_RECENTER`, `DO_BLENDING`, `DO_CHEMISTRY`, `DO_RTMA` and `DO_HOFX` to
  false. Without `DO_CYC` it also forces `DO_JEDI`/`DO_IODA` off and sets `MPASOUT_INTERVAL=none`.
- **Warm-start tracers.** The `mpasout` tracers must match `constituents.xml`, so a cycle can only
  warm start from an `mpasout` written by UFS-MPAS (or a JEDI analysis made from one).
- **Placeholder post fields.** UFS-MPAS writes every field in `fix/mpassit/*list`, but the MPAS
  convective diagnostics (`updraft_helicity_*`, `w_velocity_*`, `wind02_*`, `wind_speed_10m_*`,
  `u10m_mean`, `v10m_mean`) and `max_hail_diameter_*` are not computed yet and are 0. The UPP
  fields made from them (updraft helicity, max vertical velocity, max 10 m wind, hail size) are
  not meaningful until they are.
- **f000 output.** `output_fh` always starts with 0, so history/diag files are written at f000 as
  well. This needs a UFSATM that writes requested output before the first step; older builds never
  match hour 0, and the unmatched 0 blocks all later output. The f000 diag file holds physics
  diagnostics from before any physics has run, so most of its fields are zero.
- **Constituents.** `parm/ufs_mpas/constituents.xml` lists qv qc qr qi qs qg nc ni nr nwfa nifa
  o3mr (TEMPO aerosol-aware, not hail-aware). Check it against the file used for the UWM RTs.
- Only `sf_ruc` (lsm=3) is accepted, matching the suite. `FCST_CONVECTION_SCHEME` is ignored.
- `restart_fh` defaults to the end of the forecast, because UFSATM expects at least one
  restart time.
