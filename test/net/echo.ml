(* Answers ARP and ping for 10.0.0.2, by hand: a test of the frame link, not
   of a network stack. Stops after 30 s without a frame. *)
let my_ip = "\010\000\000\002"
let my_mac = "\002\000\000\000\000\002"

let get16 b i = (Char.code (Bytes.get b i) lsl 8) lor Char.code (Bytes.get b (i + 1))

let set16 b i v =
  Bytes.set b i (Char.unsafe_chr ((v lsr 8) land 0xff));
  Bytes.set b (i + 1) (Char.unsafe_chr (v land 0xff))

let checksum b off len =
  let sum = ref 0 in
  for i = 0 to (len / 2) - 1 do sum := !sum + get16 b (off + (2 * i)) done;
  if len land 1 = 1 then sum := !sum + (Char.code (Bytes.get b (off + len - 1)) lsl 8);
  while !sum > 0xffff do sum := (!sum land 0xffff) + (!sum lsr 16) done;
  lnot !sum land 0xffff

let is b off s = Bytes.sub_string b off (String.length s) = s

(* Turn the frame's addresses round: back to the sender, from us. *)
let ethernet_reply b =
  Bytes.blit b 6 b 0 6;
  Bytes.blit_string my_mac 0 b 6 6

let arp b n =
  if n >= 42 && get16 b 20 = 1 && is b 38 my_ip then begin
    ethernet_reply b;
    set16 b 20 2;
    Bytes.blit b 22 b 32 10;
    Bytes.blit_string my_mac 0 b 22 6;
    Bytes.blit_string my_ip 0 b 28 4;
    Zinc_net.send b 42;
    print_endline "arp"
  end

let icmp b n =
  if n >= 34 && Bytes.get b 14 = '\x45' && Bytes.get b 23 = '\001' && is b 30 my_ip then begin
    let total = get16 b 16 in
    let length = total - 20 in
    if total + 14 <= n && Bytes.get b 34 = '\008' then begin
      ethernet_reply b;
      Bytes.blit b 26 b 30 4;
      Bytes.blit_string my_ip 0 b 26 4;
      set16 b 24 0;
      set16 b 24 (checksum b 14 20);
      Bytes.set b 34 '\000';
      set16 b 36 0;
      set16 b 36 (checksum b 34 length);
      Zinc_net.send b (total + 14);
      Printf.printf "ping %d, %d bytes\n%!" (get16 b 40) length
    end
  end

let () =
  let b = Bytes.create 1600 in
  print_endline "listening on 10.0.0.2";
  let rec loop () =
    let n = Zinc_net.receive b 30_000 in
    if n > 0 then begin
      if n >= 14 then
        (match get16 b 12 with
         | 0x0806 -> arp b n
         | 0x0800 -> icmp b n
         | _ -> ());
      loop ()
    end
  in
  loop ()
