#!/bin/bash
# Catena completa di una previsione MOLOCH sul dominio @NAME@:
#   dati GFS -> preprocessing (premoloch) -> modello -> postprocessing (GRIB2) -> archivio Zarr per il visualizzatore
# Scritto dal domain wizard (make_domain.sh); cartella del dominio: @DOM@
#
# uso:  main.sh YYYYMMDDHH [ORE] [CARTELLA_CORSA] [ETICHETTA]
#   YYYYMMDDHH      data e ora di inizio della previsione (analisi GFS), es. 2026112500
#   ORE             durata in ore (predefinito 48; multiplo di 3)
#   CARTELLA_CORSA  dove lavorare (predefinito: @RUNS@/@NAME@_YYYYMMDDHH), viene creata
#   ETICHETTA       nome della corsa nel visualizzatore (predefinito: @NAME@)
# es.  @DOM@/scripts/main.sh 2026112500 48
#
# I dati GFS e il preprocessing girano qui, sul front-end; modello, postprocessing e Zarr sono tre job Slurm
# in catena: ognuno parte solo se il precedente e' finito bene. Lo script esce dopo averli messi in coda.
#
# Dati GFS in  @GFS@/YYYYMMDDHH  (cartella comune: quelli gia' presenti non vengono riscaricati).
# I campi che dipendono solo dalla griglia (land_par.bin, model_param_constant.bin) vengono calcolati da premoloch
# alla prima corsa e copiati in config/ del dominio; le corse successive li collegano da li'.
#
# Cartella del dominio:  bin/ (eseguibili)  config/ (file di input)  scripts/ (questo script e i job)  log/ (registri)
# Nella cartella della corsa: config/ (copia dei file di input, modificabile), premodel/, model/, post/
# Registri della corsa (questo script, premoloch, i tre job Slurm) in  <dominio>/log/<nome della cartella della corsa>/ ;
# chi non puo' scrivere nella cartella del dominio li trova in  CARTELLA_CORSA/log/
#
# Le cartelle predefinite (dati statici, GFS, corse, visualizzatore) vengono da moloch360.conf.
# Variabili facoltative:
#   STEPS      passi da fare, predefinito "gfs pre model post zarr" (es. STEPS="post zarr" per rifare solo quelli)
#   GFS_BASE   cartella dei dati GFS al posto di quella predefinita (i file vanno in GFS_BASE/YYYYMMDDHH)
#   GFS_DIR    cartella che contiene gia' i file GFS_YYYYMMDDHH+HHH.grib2 di questa corsa (allora niente download)
#   CONST_DIR  cartella di land_par.bin e model_param_constant.bin (predefinito: config/ del dominio)
#   GEO_DIR    cartella dei dati statici per premoloch (predefinito: @GEO@)
#   LOG_DIR    cartella dei registri di questa corsa
#   ZARR_OUT   cartella servita dal visualizzatore in cui scrivere (predefinito: quella scelta alla creazione
#              del dominio; bisogna poterci scrivere)
set -o pipefail
source @M360@/script/m360_env.sh || exit 1      # cartelle e ambiente da moloch360.conf
DOM=@DOM@
SC=$DOM/scripts
INI=$1; HRUN=${2:-48}; LABEL=${4:-@NAME@}
if ! [[ $INI =~ ^[0-9]{10}$ ]] || ! [[ $HRUN =~ ^[0-9]+$ ]] || [ $((HRUN % 3)) -ne 0 ] || [ $HRUN -lt 3 ]; then sed -n 2,11p "$0"; exit 2; fi
RUN=${3:-@RUNS@/@NAME@_$INI}
STEPS=${STEPS:-gfs pre model post zarr}
has() { [[ " $STEPS " == *" $1 "* ]]; }
mkdir -p $RUN/config || exit 1
RUN=$(cd $RUN && pwd); cd $RUN
# registri: nella cartella del dominio se ci si puo' scrivere, altrimenti nella corsa
LOG=${LOG_DIR:-$DOM/log/$(basename $RUN)}
mkdir -p $LOG 2>/dev/null && [ -w $LOG ] || { LOG=$RUN/log; mkdir -p $LOG || exit 1; }
exec > >(tee -a $LOG/main.log) 2>&1
GFS=${GFS_DIR:-${GFS_BASE:-@GFS@}/$INI}
echo "$(date '+%Y-%m-%d %H:%M:%S') dominio: @NAME@   inizio: $INI   durata: $HRUN h   corsa: $RUN   passi: $STEPS"
echo "registri: $LOG"

# file di input: copiati dalla cartella del dominio solo se mancano, cosi' le modifiche fatte nella corsa restano
for f in $DOM/config/*.inp; do [ -e config/$(basename $f) ] || cp $f config/; done
# durata della previsione nella namelist del modello
sed -i "s/^\(.*\)hrun *= *[0-9.]*,/\1hrun = $HRUN.,/" config/moloch360.inp
grep -q "hrun = $HRUN\.," config/moloch360.inp || { echo "ERRORE: hrun non trovato in config/moloch360.inp"; exit 1; }

# 1. dati GFS (0.25 gradi, ogni 3 ore) sull'area del dominio piu' un margine: scripts/get_gfs.sh
if has gfs; then
  if [ -n "$GFS_DIR" ]; then
    MISSING=0
    for h in $(seq 0 3 $HRUN); do [ -s $GFS/GFS_${INI}+$(printf '%03d' $h).grib2 ] || MISSING=$((MISSING + 1)); done
    [ $MISSING -eq 0 ] || { echo "ERRORE: in $GFS_DIR mancano $MISSING file GFS_${INI}+HHH.grib2"; exit 1; }
    echo "[gfs] file in $GFS"
  else
    $SC/get_gfs.sh $INI $HRUN ${GFS_BASE:-@GFS@} | sed 's/^/[gfs] /'; [ ${PIPESTATUS[0]} -eq 0 ] || { echo "ERRORE: dati GFS non disponibili"; exit 1; }
  fi
fi

# 2. preprocessing; i campi costanti della griglia stanno in config/ del dominio (creati alla prima corsa, poi collegati)
if has pre; then
  CONST=${CONST_DIR:-$DOM/config}
  if [ -s $CONST/land_par.bin ] && [ -s $CONST/model_param_constant.bin ]; then
    echo "[pre] premoloch (land_par.bin e model_param_constant.bin collegati da $CONST) ..."
  else
    echo "[pre] premoloch (prima corsa: calcola land_par.bin e model_param_constant.bin, poi copiati in $CONST) ..."
  fi
  START=$(date +%s)
  MOLOCH_CONST_DIR=$CONST PREMOLOCH_EXE=$DOM/bin/premoloch $SC/run_premoloch.sh $INI $HRUN 3 $GFS ${GEO_DIR:-@GEO@} $RUN/config/moloch360.inp $RUN/premodel
  [ -e premodel/premoloch.log ] && cp premodel/premoloch.log $LOG/
  NIN=$(ls premodel/input_atm_*.mhf 2>/dev/null | wc -l)
  if [ $NIN -ne $((HRUN / 3 + 1)) ]; then echo "ERRORE: premoloch ha scritto $NIN file invece di $((HRUN / 3 + 1)), vedere $LOG/premoloch.log"; exit 1; fi
  echo "[pre] fatto in $(( $(date +%s) - START )) s: $NIN istanti"
fi

# 3-5. job Slurm in catena, lanciati dalla cartella della corsa con gli script del dominio
DEP=""
submit() {          # submit NOME sbatch-args...: mette in coda dopo il job precedente; registro in $LOG/slurm_NOME_<job>.out
  local name=$1; shift
  local id
  id=$(sbatch --parsable $DEP --output=$LOG/slurm_${name}_%j.out "$@") || { echo "ERRORE: sbatch fallito per $name"; exit 1; }
  id=${id%%;*}
  echo "[$name] job $id in coda${DEP:+ (dopo ${DEP#--dependency=afterok:})}"
  DEP="--dependency=afterok:$id"
}
if has model; then
  ls premodel/input_atm_*.mhf > /dev/null 2>&1 || { echo "ERRORE: manca il preprocessing in $RUN/premodel"; exit 1; }
  submit model $SC/moloch_job.sh
fi
if has post; then submit post $SC/postmoloch_job.sh; fi
if has zarr; then
  WWW=${ZARR_OUT:-@WWW@}
  mkdir -p $WWW/data 2>/dev/null; [ -w $WWW/data ] || { echo "ERRORE: non si puo' scrivere in $WWW/data: usare ZARR_OUT=cartella"; exit 1; }
  submit zarr $SC/zarr_job.sh $RUN/post/grib2 $LABEL $WWW
fi
echo "registri: $LOG/slurm_*.out   coda: squeue -u $USER"
