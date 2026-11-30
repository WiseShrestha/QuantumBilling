defmodule QuantumBilling.TemplatesTest do
  @moduledoc """
  Templates carry the design a customer's invoices are printed with, so the
  rules that matter here are about what is allowed to change and when.
  """
  use QuantumBilling.DataCase, async: false

  alias QuantumBilling.Invoices
  alias QuantumBilling.Settings
  alias QuantumBilling.Templates
  alias QuantumBilling.Templates.InvoiceTemplate
  alias QuantumBillingWeb.InvoiceDoc.Catalog
  alias QuantumBillingWeb.InvoiceDoc.Document
  alias QuantumBillingWeb.InvoiceDoc.Layout

  defp classic_xml, do: Layout.to_xml(Catalog.classic())

  defp create(attrs) do
    {:ok, template} =
      Templates.create_template(
        Map.merge(%{"name" => "Test", "layout_xml" => classic_xml()}, attrs)
      )

    template
  end

  defp invoice_under(%InvoiceTemplate{} = template) do
    Repo.insert!(%Invoices.Invoice{
      invoice_number: "INV-#{System.unique_integer([:positive])}",
      invoice_date: ~D[2026-03-01],
      place_of_supply: "Maharashtra (27)",
      client_name: "Delta Retailers",
      grand_total: 1_180,
      status: "Draft",
      template_id: template.id
    })
  end

  describe "ensure_default/0" do
    test "seeds one template and is idempotent" do
      assert Templates.default_template() == nil

      first = Templates.ensure_default()
      assert first.is_default
      assert first.name == "Classic"

      assert Templates.ensure_default().id == first.id
      assert length(Templates.list_templates()) == 1
    end

    # Only runs on an installation that has no templates yet.
    test "seeds the stock layout" do
      template = Templates.ensure_default()
      items = template |> Templates.document_of() |> block(:items)

      assert template.accent == "#18181b"
      assert Enum.map(items.children, & &1.field) == Catalog.item_fields()
    end
  end

  describe "set_default/1" do
    test "clears the previous default" do
      first = Templates.ensure_default()
      second = create(%{"name" => "Second"})

      {:ok, second} = Templates.set_default(second)

      assert second.is_default
      refute Repo.reload!(first).is_default
      assert Templates.default_template().id == second.id
    end

    # The partial unique index enforces a single default.
    test "a second default cannot be written directly" do
      Templates.ensure_default()

      assert {:error, changeset} =
               Templates.create_template(%{
                 "name" => "Sneaky",
                 "layout_xml" => classic_xml(),
                 "is_default" => true
               })

      refute changeset.valid?
    end
  end

  describe "duplicate_template/1" do
    test "copies the design without copying the default flag" do
      original = Templates.ensure_default()

      {:ok, copy} = Templates.duplicate_template(original)

      assert copy.name == "Classic copy"
      assert copy.layout_xml == original.layout_xml
      assert copy.accent == original.accent
      refute copy.is_default
    end

    test "editing the copy leaves the original alone" do
      original = Templates.ensure_default()
      {:ok, copy} = Templates.duplicate_template(original)

      edited = copy |> Templates.document_of() |> drop(:amount_in_words)
      {:ok, _copy} = Templates.update_template(copy, %{"layout_xml" => Layout.to_xml(edited)})

      assert original
             |> Repo.reload!()
             |> Templates.document_of()
             |> Document.has_type?(:amount_in_words)
    end

    test "a second copy does not collide with the first" do
      original = Templates.ensure_default()

      {:ok, _first} = Templates.duplicate_template(original)
      {:ok, second} = Templates.duplicate_template(original)

      assert second.name == "Classic copy 2"
    end
  end

  describe "create_template/1 and update_template/2" do
    test "malformed XML is a changeset error on the layout, not a crash" do
      assert {:error, changeset} =
               Templates.create_template(%{"name" => "Broken", "layout_xml" => "<not-xml"})

      assert %{layout_xml: [message]} = errors_on(changeset)
      assert message =~ "not valid XML"
    end

    test "a layout with no item table is refused" do
      xml = Catalog.classic() |> drop(:items) |> Layout.to_xml()

      assert {:error, changeset} =
               Templates.create_template(%{"name" => "Itemless", "layout_xml" => xml})

      assert %{layout_xml: [message]} = errors_on(changeset)
      assert message =~ "items"
    end

    test "an accent that is not a colour is refused" do
      assert {:error, changeset} =
               Templates.create_template(%{
                 "name" => "Loud",
                 "layout_xml" => classic_xml(),
                 "accent" => "red"
               })

      assert %{accent: _} = errors_on(changeset)
    end

    test "two live templates cannot share a name" do
      create(%{"name" => "Taken"})

      assert {:error, changeset} =
               Templates.create_template(%{"name" => "Taken", "layout_xml" => classic_xml()})

      assert %{name: _} = errors_on(changeset)
    end
  end

  describe "delete_template/2" do
    # Archives rather than deletes, so it can be restored.
    test "moves the template to the Bin rather than removing it" do
      template = create(%{"name" => "Unused"})

      assert {:ok, archived} = Templates.delete_template(template)
      assert %DateTime{} = archived.archived_at

      assert Templates.list_templates() == []
      assert Enum.map(Templates.list_archived_templates(), & &1.id) == [template.id]
      assert Templates.get_archived_template(template.id).name == "Unused"
    end

    test "deleting what is already in the Bin changes nothing" do
      {:ok, archived} = Templates.delete_template(create(%{"name" => "Unused"}))

      assert {:ok, again} = Templates.delete_template(archived)
      assert again.archived_at == archived.archived_at
    end

    test "get_archived_template/1 finds only what is in the Bin" do
      live = create(%{"name" => "Live"})

      assert Templates.get_archived_template(live.id) == nil
      assert Templates.get_archived_template("not-an-id") == nil
    end
  end

  describe "restore_template/2" do
    test "puts the template back in the list under its own name" do
      {:ok, archived} = Templates.delete_template(create(%{"name" => "Letterhead"}))

      assert {:ok, restored} = Templates.restore_template(archived)
      assert restored.archived_at == nil
      assert restored.name == "Letterhead"

      assert Enum.map(Templates.list_templates(), & &1.id) == [restored.id]
      assert Templates.list_archived_templates() == []
    end

    # Names are unique among live templates only, so the name may have been
    # taken while the design was in the Bin.
    test "comes back under a free name when its own has been taken since" do
      {:ok, archived} = Templates.delete_template(create(%{"name" => "Letterhead"}))
      create(%{"name" => "Letterhead"})

      assert {:ok, restored} = Templates.restore_template(archived)
      assert restored.name == "Letterhead (restored)"
      assert length(Templates.list_templates()) == 2
    end

    test "does not come back as the default" do
      first = Templates.ensure_default()
      second = create(%{"name" => "Second"})
      {:ok, second} = Templates.set_default(second)

      {:ok, archived} = Templates.delete_template(second)
      {:ok, _first} = Templates.set_default(Repo.reload!(first))

      assert {:ok, restored} = Templates.restore_template(archived)
      refute restored.is_default
      assert Templates.default_template().id == first.id
    end
  end

  describe "purge_template/2" do
    test "removes an archived template nothing points at" do
      {:ok, archived} = Templates.delete_template(create(%{"name" => "Unused"}))

      refute Templates.in_use?(archived)
      assert {:ok, _purged} = Templates.purge_template(archived)
      refute Repo.get(InvoiceTemplate, archived.id)
    end

    test "is refused while an invoice was issued under it" do
      template = create(%{"name" => "Issued"})
      invoice_under(template)
      {:ok, archived} = Templates.delete_template(template)

      assert Templates.in_use?(archived)
      assert {:error, :in_use} = Templates.purge_template(archived)
      assert Repo.get(InvoiceTemplate, archived.id)
    end

    # An invoice in the Bin can be restored, and has to find its design still
    # there when it is.
    test "is refused while an invoice in the Bin was issued under it" do
      template = create(%{"name" => "Issued"})
      {:ok, _binned} = template |> invoice_under() |> Invoices.delete_invoice()
      {:ok, archived} = Templates.delete_template(template)

      assert {:error, :in_use} = Templates.purge_template(archived)
    end

    test "is refused for a template that is not in the Bin" do
      template = create(%{"name" => "Live"})

      assert {:error, :not_in_bin} = Templates.purge_template(template)
      assert Repo.get(InvoiceTemplate, template.id)
    end
  end

  describe "document_for/1" do
    # A page view must not insert a row.
    test "falls back to the stock layout when no design exists" do
      {document, accent, _logo} = Templates.document_for(%QuantumBilling.Invoices.Invoice{})

      assert accent == "#18181b"
      assert Enum.map(document.blocks, & &1.type) == Enum.map(Catalog.classic().blocks, & &1.type)
      assert Templates.default_template() == nil, "rendering must not create a design"
    end

    test "uses the default template once one exists" do
      Templates.ensure_default()
      second = create(%{"name" => "Bold", "accent" => "#B91C1C"})
      {:ok, _second} = Templates.set_default(second)

      {_document, accent, _logo} = Templates.document_for(%QuantumBilling.Invoices.Invoice{})

      assert accent == "#B91C1C"
    end

    test "the logo comes from the organisation, not the template" do
      Templates.ensure_default()

      {:ok, _organization} =
        Settings.put_logo(Settings.get_organization(), "/uploads/mark0000.png")

      {_document, _accent, logo} = Templates.document_for(%QuantumBilling.Invoices.Invoice{})

      assert logo == "/uploads/mark0000.png"
    end
  end

  # Structure is frozen at issue; branding stays live.
  describe "the layout an issued invoice keeps" do
    setup do
      template = Templates.ensure_default()
      {:ok, invoice} = Invoices.create_invoice(invoice_attrs())

      %{template: template, invoice: invoice}
    end

    test "the design is frozen onto the invoice at issue", %{template: template, invoice: invoice} do
      assert invoice.template_id == template.id
      assert invoice.layout_xml == template.layout_xml
    end

    test "editing the template does not change an invoice already issued",
         %{template: template, invoice: invoice} do
      invoice = Repo.update!(Ecto.Changeset.change(invoice, status: "E-Invoice Generated"))

      trimmed = template |> Templates.document_of() |> drop(:amount_in_words)

      {:ok, _template} =
        Templates.update_template(template, %{"layout_xml" => Layout.to_xml(trimmed)})

      {document, _accent, _logo} = Templates.document_for(Repo.reload!(invoice))

      assert Document.has_type?(document, :amount_in_words),
             "a template edit rewrote a document that had already been issued"
    end

    # The other half of the rule: a rebrand is meant to reach everything.
    test "recolouring the template does reach an invoice already issued",
         %{template: template, invoice: invoice} do
      invoice = Repo.update!(Ecto.Changeset.change(invoice, status: "E-Invoice Generated"))
      {:ok, _template} = Templates.update_template(template, %{"accent" => "#B91C1C"})

      {_document, accent, _logo} = Templates.document_for(Repo.reload!(invoice))

      assert accent == "#B91C1C"
    end

    test "a draft picks up a template edit when it is next saved",
         %{template: template, invoice: invoice} do
      trimmed = template |> Templates.document_of() |> drop(:amount_in_words)

      {:ok, _template} =
        Templates.update_template(template, %{"layout_xml" => Layout.to_xml(trimmed)})

      assert invoice.status == "Draft"
      {:ok, invoice} = Invoices.update_invoice(invoice, %{"remarks" => "Touched"})

      {document, _accent, _logo} = Templates.document_for(invoice)
      refute Document.has_type?(document, :amount_in_words)
    end

    # Judged by the stored status, so a save that also changes the status cannot
    # re-freeze the document.
    test "a non-draft snapshot cannot be rewritten even when sent explicitly",
         %{invoice: invoice} do
      invoice = Repo.update!(Ecto.Changeset.change(invoice, status: "E-Invoice Generated"))
      original = invoice.layout_xml

      {:ok, invoice} =
        Invoices.update_invoice(invoice, %{"layout_xml" => "<invoice-template version=\"1\"/>"})

      assert invoice.layout_xml == original
    end

    test "an invoice issued before layouts existed falls through to the default",
         %{invoice: invoice} do
      {:ok, invoice} =
        invoice
        |> Ecto.Changeset.change(%{layout_xml: nil, template_id: nil})
        |> Repo.update()

      {document, _accent, _logo} = Templates.document_for(invoice)

      assert Document.has_type?(document, :items)
    end
  end

  describe "document_of/1" do
    # A saved invoice being unopenable is a worse failure than being drawn with
    # the wrong design. The changeset already refuses to *write* invalid XML.
    test "a row whose XML no longer parses renders the stock layout" do
      template = %InvoiceTemplate{layout_xml: "<broken"}

      assert Templates.document_of(template).blocks == Catalog.classic().blocks
    end
  end

  defp invoice_attrs do
    %{
      "invoice_date" => Date.to_iso8601(~D[2026-04-18]),
      "place_of_supply" => "Maharashtra (27)",
      "client_name" => "Northwind Traders",
      "items" => %{
        "0" => %{"description" => "Design retainer", "quantity" => "2", "rate" => "500"}
      }
    }
  end

  defp block(document, type), do: Enum.find(document.blocks, &(&1.type == type))

  defp drop(document, type) do
    %{document | blocks: Enum.reject(document.blocks, &(&1.type == type))}
  end
end
